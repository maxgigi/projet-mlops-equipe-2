#!/usr/bin/env bash
# =============================================================================
# bench/run_scenario.sh : lance un scénario k6 avec N répétitions
#                                                            [S'EXÉCUTE SUR LAB-LOAD]
#
# Usage : ./run_scenario.sh <b1|b2|b5> [répétitions=3] [pause_en_secondes=60]
#
# Le protocole (§9 du sujet) exige au moins 3 répétitions par scénario, avec un
# retour au repos entre deux répétitions. Chaque répétition produit :
#   - results/<SCÉNARIO>-<date>-run<n>.json       : synthèse k6 (--summary-export) ;
#   - results/<SCÉNARIO>-<date>-run<n>.meta.json  : heure de début et de fin du run,
#     cible, namespace et étiquette de la campagne. analyze.py s'en sert pour
#     tracer les timelines (interrogation de Prometheus sur la durée du run).
#
# Variables d'environnement facultatives :
#   RESULTS_DIR    : dossier où écrire les résultats (défaut : <ce dossier>/results).
#   CAMPAIGN_LABEL : étiquette libre de la campagne, reprise dans les graphiques
#                    (ex. "limite CPU 0.5"). Utile pour comparer deux campagnes.
#
# Exemple : ./run_scenario.sh b1                  # 3 répétitions de B1, pause de 60 s
#           CAMPAIGN_LABEL="HPA max 1" ./run_scenario.sh b2 3 120
# =============================================================================
set -euo pipefail

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCENARIO="${1:-}"
REPS="${2:-3}"
PAUSE="${3:-60}"

case "${SCENARIO}" in
  b1|b2|b5) ;;
  *) echo "Usage : $0 <b1|b2|b5> [répétitions=3] [pause_s=60]" >&2; exit 1 ;;
esac

# target.env (généré à l'installation) définit URL, et PROM_URL / APP_NAMESPACE /
# APP_NAME. Les trois derniers peuvent manquer sur une installation ancienne.
# shellcheck disable=SC1091
source "${BENCH_DIR}/target.env"

# Prévol API : vérifie que lab-load atteint réellement l'API d'inférence avant
# de lancer k6. Le test ajoute une requête de diagnostic dans les métriques HTTP.
PREFLIGHT_PAYLOAD='{"instances": [[8.3252, 41.0, 6.98, 1.02, 322.0, 2.55, 37.88, -122.23]]}'
if ! PREFLIGHT_RESPONSE="$(curl -fsS -m 15 -X POST "${URL}" \
    -H 'Content-Type: application/json' -d "${PREFLIGHT_PAYLOAD}")"; then
  echo "[ERREUR] L'API cible n'est pas joignable depuis lab-load : ${URL}" >&2
  exit 1
fi
if ! python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if "predictions" in d else 1)' <<<"${PREFLIGHT_RESPONSE}"; then
  echo "[ERREUR] L'URL répond, mais ne renvoie pas le JSON d'inférence attendu (clé predictions)." >&2
  echo "Réponse : ${PREFLIGHT_RESPONSE}" >&2
  exit 1
fi
echo "[OK] API d'inférence joignable : ${URL}"

# Dossier des résultats : variable RESULTS_DIR si fournie (bench.sh la renseigne),
# sinon le sous-dossier results/ à côté de ce script. Un ~ initial est développé.
RESULTS_DIR="${RESULTS_DIR:-${BENCH_DIR}/results}"
RESULTS_DIR="${RESULTS_DIR/#\~/$HOME}"
mkdir -p "${RESULTS_DIR}"

STAMP="$(date +%Y%m%d-%H%M%S)"   # évite d'écraser les résultats d'une campagne précédente
NAME="$(echo "${SCENARIO}" | tr '[:lower:]' '[:upper:]')"   # b2 -> B2

# write_meta <fichier> <run> <début> <fin> : écrit le .meta.json (JSON via python3,
# qui échappe correctement une étiquette contenant des guillemets).
write_meta() {
  python3 - "$@" <<'PY'
import json, os, sys
path, run, start, end = sys.argv[1:5]
meta = {
    "scenario": os.environ["META_SCENARIO"],
    "stamp": os.environ["META_STAMP"],
    "run": int(run),
    "start_epoch": int(start),
    "end_epoch": int(end),
    "label": os.environ.get("CAMPAIGN_LABEL", ""),
    "url": os.environ.get("URL", ""),
    "prom_url": os.environ.get("PROM_URL", ""),
    "namespace": os.environ.get("APP_NAMESPACE", ""),
    "app": os.environ.get("APP_NAME", ""),
    "testid": os.environ.get("META_TEST_ID", ""),
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(meta, fh, ensure_ascii=False, indent=2)
PY
}

echo "Scénario ${NAME} : ${REPS} répétition(s), cible ${URL}"
[[ -n "${CAMPAIGN_LABEL:-}" ]] && echo "Étiquette de la campagne : ${CAMPAIGN_LABEL}"

# k6 publie ses métriques temps réel dans Prometheus. Cette sortie est facultative
# pour préserver la compatibilité avec les anciennes installations ; les JSON k6
# et l'analyse CSV restent produits dans tous les cas.
K6_OUTPUT_ARGS=()
PROM_RW_URL="${PROM_RW_URL:-}"
if [[ -z "${PROM_RW_URL}" && -n "${PROM_URL:-}" ]]; then
  PROM_RW_URL="${PROM_URL%/}/api/v1/write"
fi
if [[ -n "${PROM_URL:-}" ]]; then
  if PROM_FLAGS="$(curl -fsS -m 10 "${PROM_URL%/}/api/v1/status/flags" 2>/dev/null)" \
    && python3 -c 'import json,sys; d=json.load(sys.stdin).get("data",{}); sys.exit(0 if str(d.get("web.enable-remote-write-receiver", "")).lower()=="true" else 1)' <<<"${PROM_FLAGS}"; then
    export K6_PROMETHEUS_RW_SERVER_URL="${PROM_RW_URL}"
    export K6_PROMETHEUS_RW_TREND_STATS='p(50),p(95),p(99),avg,min,max'
    export K6_PROMETHEUS_RW_PUSH_INTERVAL='5s'
    # Garder les séries interrogeables après la fin du run (comportement par défaut k6).
    export K6_PROMETHEUS_RW_STALE_MARKERS='false'
    export K6_PROMETHEUS_RW_LABELS='project=p5,source=lab-load'
    K6_OUTPUT_ARGS=(-o experimental-prometheus-rw)
    echo "Métriques k6 en direct -> ${K6_PROMETHEUS_RW_SERVER_URL}"
  else
    echo "[AVERTISSEMENT] Le récepteur Prometheus Remote Write ne répond pas ou est désactivé."
    echo "                Les benchmarks continueront, mais le dashboard Benchmark Monitoring restera sans métriques k6 en direct."
    echo "                Relance ./install.sh --only monitoring sur l'hôte pour l'activer."
  fi
else
  echo "[AVERTISSEMENT] PROM_URL absent de target.env : export k6 vers Grafana désactivé."
fi

for run in $(seq 1 "${REPS}"); do
  echo "--- Répétition ${run}/${REPS} ---"
  BASE="${RESULTS_DIR}/${NAME}-${STAMP}-run${run}"
  TEST_ID="${NAME}-${STAMP}-run${run}"
  CAMPAIGN_TAG="${CAMPAIGN_LABEL:-sans-etiquette}"

  START="$(date +%s)"
  k6 run -e SCENARIO="${SCENARIO}" -e URL="${URL}" \
    --tag "testid=${TEST_ID}" \
    --tag "bench_scenario=${SCENARIO}" \
    --tag "campaign=${CAMPAIGN_TAG}" \
    "${K6_OUTPUT_ARGS[@]}" \
    --summary-export="${BASE}.json" \
    "${BENCH_DIR}/k6/load.js"
  END="$(date +%s)"

  # Confirmer que Prometheus a effectivement reçu les métriques de cette répétition.
  # Cette vérification est informative : les JSON/CSV restent la référence durable.
  if (( ${#K6_OUTPUT_ARGS[@]} > 0 )); then
    K6_SERIES_QUERY="count(k6_http_reqs_total{testid=\"${TEST_ID}\"})"
    K6_SERIES_FOUND=0
    for attempt in 1 2 3 4 5 6; do
      K6_QUERY_RESPONSE="$(curl -fsS -G -m 8 \
        --data-urlencode "query=${K6_SERIES_QUERY}" \
        "${PROM_URL%/}/api/v1/query" 2>/dev/null || true)"
      if python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("status")=="success" and d.get("data",{}).get("result") else 1)' \
          <<<"${K6_QUERY_RESPONSE}" 2>/dev/null; then
        K6_SERIES_FOUND=1
        break
      fi
      sleep 3
    done
    if (( K6_SERIES_FOUND == 1 )); then
      echo "[OK] Prometheus a reçu les métriques k6 pour ${TEST_ID}."
    else
      echo "[AVERTISSEMENT] Aucune série k6 trouvée pour ${TEST_ID} dans Prometheus." >&2
      echo "Vérifie le récepteur Remote Write et le réseau lab-load -> lab-k8s." >&2
    fi
  fi

  # Diagnostic du côté serveur : vérifier que les requêtes ont atteint FastAPI.
  if [[ -n "${PROM_URL:-}" && -n "${APP_NAMESPACE:-}" && -n "${APP_NAME:-}" ]]; then
    APP_REQUEST_QUERY="sum(increase(http_requests_total{namespace=\"${APP_NAMESPACE}\",service=\"${APP_NAME}\",handler=~\".*predict.*\"}[5m]))"
    APP_QUERY_RESPONSE="$(curl -fsS -G -m 8 --data-urlencode "query=${APP_REQUEST_QUERY}" \
      "${PROM_URL%/}/api/v1/query" 2>/dev/null || true)"
    APP_REQUESTS="$(python3 -c 'import json,sys; d=json.load(sys.stdin); r=d.get("data",{}).get("result",[]); print(r[0]["value"][1] if r else "0")' \
      <<<"${APP_QUERY_RESPONSE}" 2>/dev/null || echo 0)"
    echo "[INFO] Requêtes d'inférence vues par Prometheus sur 5 min : ${APP_REQUESTS}"
  fi

  META_SCENARIO="${NAME}" META_STAMP="${STAMP}" META_TEST_ID="${TEST_ID}" \
    write_meta "${BASE}.meta.json" "${run}" "${START}" "${END}"

  if (( run < REPS )); then
    echo "Pause de ${PAUSE} s (retour au repos du système)..."
    sleep "${PAUSE}"
  fi
done
echo "Terminé. Résultats dans ${RESULTS_DIR}/"
echo "Analyse : python3 ${BENCH_DIR}/analyze.py --results ${RESULTS_DIR}"

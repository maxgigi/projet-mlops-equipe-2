#!/usr/bin/env bash
# =============================================================================
# scripts/50_verify.sh : vérifie la chaîne de mesure         [S'EXÉCUTE SUR LAB-K8S]
#
# Teste chaque maillon de : Pod -> cAdvisor/kubelet -> Prometheus -> Grafana
#   1. les pods de monitoring et de l'appli sont-ils prêts ?
#   2. Prometheus répond-il ?
#   3. Prometheus a-t-il des métriques CPU pour le namespace de l'appli ?
#   4. kube-state-metrics fournit-il le nombre de réplicas ?
#   5. Grafana répond-il ?
#
# Ce script ne génère pas de charge : pour voir bouger les courbes, lance
# ~/p5/bench/run_scenario.sh sur lab-load (ou le test de 5 min du guide).
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
load_config
export KUBECONFIG="${HOME}/.kube/config"
K8S_EFFECTIVE_MODE="$(load_k8s_mode)"

PROM_URL="http://localhost:${PROM_PORT}"
FAILURES=0   # compteur de vérifications échouées

# prom_count "<requête PromQL>" : affiche le nombre de séries renvoyées par
# Prometheus pour la requête (0 si aucune ou si Prometheus est injoignable).
prom_count() {
  curl -s -m 10 --data-urlencode "query=$1" "${PROM_URL}/api/v1/query" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    print(len(json.load(sys.stdin)["data"]["result"]))
except Exception:
    print(0)
'
}

# check "description" commande... : exécute la commande et affiche OK / ÉCHEC.
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    ok "${desc}"
  else
    warn "ÉCHEC : ${desc}"
    FAILURES=$(( FAILURES + 1 ))
  fi
}

# series_exist "<requête>" : réussit si la requête renvoie au moins une série.
series_exist() { [[ "$(prom_count "$1")" -gt 0 ]]; }

step "0. Type de cluster Kubernetes"
check "Mode Kubernetes effectif : ${K8S_EFFECTIVE_MODE}" kubectl get nodes -o wide
if [[ "${K8S_EFFECTIVE_MODE}" == "existing" ]]; then
  k3s_not_running_on_shared_node() { ! is_k3s_service_active; }
  check "Le projet n'utilise pas le service k3s sur le cluster partagé" k3s_not_running_on_shared_node
fi

step "1. Isolation des namespaces P5"
check "Namespace applicatif ${APP_NAMESPACE} identifié comme P5" \
  bash -c '[[ "$(kubectl -n "$1" get configmap p5-project-ownership -o jsonpath="{.data.owner}" 2>/dev/null)" == "p5-lab" ]]' _ "${APP_NAMESPACE}"
check "Namespace monitoring ${MONITORING_NAMESPACE} identifié comme P5" \
  bash -c '[[ "$(kubectl -n "$1" get configmap p5-project-ownership -o jsonpath="{.data.owner}" 2>/dev/null)" == "p5-lab" ]]' _ "${MONITORING_NAMESPACE}"

step "2. Pods prêts"
check "Pods de monitoring (${MONITORING_NAMESPACE}) prêts" \
  kubectl -n "${MONITORING_NAMESPACE}" wait --for=condition=Ready pod \
    --all --timeout=120s
check "Pod de l'appli (${APP_NAMESPACE}) prêt" \
  kubectl -n "${APP_NAMESPACE}" wait --for=condition=Ready pod \
    -l "app=${APP_NAME}" --timeout=60s

step "3. Prometheus répond"
check "API Prometheus sur ${PROM_URL}" curl -sf -m 10 "${PROM_URL}/-/ready"

remote_write_receiver_enabled() {
  local flags
  flags="$(curl -fsS -m 10 "${PROM_URL%/}/api/v1/status/flags")" || return 1
  python3 -c 'import json,sys; d=json.load(sys.stdin).get("data",{}); sys.exit(0 if str(d.get("web.enable-remote-write-receiver", "")).lower()=="true" else 1)' <<<"${flags}"
}
check "Récepteur Prometheus Remote Write actif pour k6" remote_write_receiver_enabled

step "4. Scrape de l'application d'inférence"
# Le ServiceMonitor doit être présent et son endpoint doit être UP dans Prometheus.
check "ServiceMonitor ${APP_NAMESPACE}/${APP_NAME} présent" \
  kubectl -n "${APP_NAMESPACE}" get servicemonitor "${APP_NAME}"
QUERY_APP_UP="up{namespace=\"${APP_NAMESPACE}\",service=\"${APP_NAME}\"}"
check "Cible /metrics de l'application UP dans Prometheus" \
  wait_until "scrape de l'application" 180 series_exist "${QUERY_APP_UP}"
QUERY_APP_REQUESTS="http_requests_total{namespace=\"${APP_NAMESPACE}\",service=\"${APP_NAME}\"}"
check "Métriques HTTP FastAPI présentes" \
  wait_until "métriques HTTP FastAPI" 180 series_exist "${QUERY_APP_REQUESTS}"
QUERY_APP_LATENCY="http_request_duration_highr_seconds_bucket{namespace=\"${APP_NAMESPACE}\",service=\"${APP_NAME}\"}"
check "Histogramme de latence FastAPI présent" \
  wait_until "histogramme de latence FastAPI" 180 series_exist "${QUERY_APP_LATENCY}"
if series_exist 'k6_http_reqs_total'; then
  ok "Métriques k6 déjà présentes dans Prometheus."
else
  info "Aucune série k6 trouvée : Benchmark Monitoring restera vide tant qu'un run n'aura pas réussi son export Remote Write."
fi

step "5. Métriques CPU du namespace ${APP_NAMESPACE}"
# Prometheus collecte toutes les ~30 s : on laisse jusqu'à 3 minutes.
QUERY_CPU="container_cpu_usage_seconds_total{namespace=\"${APP_NAMESPACE}\",container!=\"\"}"
check "Séries CPU présentes dans Prometheus" \
  wait_until "premières métriques CPU" 180 series_exist "${QUERY_CPU}"

step "6. Nombre de réplicas (kube-state-metrics)"
QUERY_REP="kube_deployment_status_replicas{namespace=\"${APP_NAMESPACE}\"}"
check "Série « réplicas » présente dans Prometheus" \
  wait_until "métriques de réplicas" 180 series_exist "${QUERY_REP}"

step "7. Grafana répond"
check "Grafana sur le port ${GRAFANA_PORT}" curl -sf -m 10 "http://localhost:${GRAFANA_PORT}/api/health"

step "8. Dashboard Kubernetes Overview et page d'accueil"
GRAFANA_PASS="$(kubectl -n "${MONITORING_NAMESPACE}" get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d)"
grafana_api() { curl -sS -m 15 -u "admin:${GRAFANA_PASS}" "http://localhost:${GRAFANA_PORT}$1"; }
dashboard_home_exists() {
  grafana_api /api/dashboards/uid/p5-k8s-overview | python3 -c '
import json,sys
try: sys.exit(0 if json.load(sys.stdin).get("dashboard",{}).get("uid")=="p5-k8s-overview" else 1)
except Exception: sys.exit(1)'
}
org_home_is_set() {
  grafana_api /api/org/preferences | python3 -c '
import json,sys
try: sys.exit(0 if json.load(sys.stdin).get("homeDashboardUID")=="p5-k8s-overview" else 1)
except Exception: sys.exit(1)'
}
check "Dashboard « P5 - Kubernetes Overview » provisionné" \
  wait_until "dashboard Kubernetes Overview" 120 dashboard_home_exists
check "Dashboard Kubernetes Overview défini comme page d'accueil par défaut" org_home_is_set

for dashboard in \
  "p5-kubernetes-resources|Kubernetes Resources (CPU, mémoire, requests, limites, throttling)" \
  "p5-mlops-inference|MLOps / Inference Monitoring (débit, erreurs HTTP, latence)" \
  "p5-benchmark-monitoring|Benchmark Monitoring (charge k6, VUs, débit, latence, erreurs)" \
  "p5-plateforme|Infrastructure Overview (CPU, mémoire, réplicas, latence)"; do
  uid="${dashboard%%|*}"
  expected_title="${dashboard#*|}"
  dashboard_matches() {
    grafana_api "/api/dashboards/uid/${uid}" | python3 -c \
      'import json,sys; d=json.load(sys.stdin).get("dashboard",{}); sys.exit(0 if d.get("uid")==sys.argv[1] and d.get("title")==sys.argv[2] else 1)' \
      "${uid}" "${expected_title}"
  }
  check "Dashboard « ${expected_title} » provisionné" \
    wait_until "dashboard ${expected_title}" 120 dashboard_matches
done

# --- 7. Alertes Grafana (provisionnées par 30_monitoring.sh) ----------------
if [[ "${ALERTING_ENABLED:-non}" == "oui" ]]; then
  step "9. Règles d'alerte et point de contact (Grafana)"
  # Nombre de règles attendues : celles du fichier généré par build_alerting.py.
  EXPECTED_RULES="$(python3 -c '
import sys, yaml
try:
    v = yaml.safe_load(open(sys.argv[1]))
    groups = v["grafana"]["alerting"]["rules.yaml"]["groups"]
    print(sum(len(g["rules"]) for g in groups))
except Exception:
    print(0)' "${HOME}/p5/k8s/values-alerting.yaml")"

  # Règles chargées par Grafana (la liste JSON de l'API de provisioning).
  alert_rules_loaded() {
    local count
    count="$(grafana_api /api/v1/provisioning/alert-rules | python3 -c '
import json, sys
try:
    print(len(json.load(sys.stdin)))
except Exception:
    print(-1)')"
    (( count >= EXPECTED_RULES && EXPECTED_RULES > 0 ))
  }
  # Le point de contact « p5-email » existe-t-il ?
  contact_point_exists() {
    grafana_api /api/v1/provisioning/contact-points | python3 -c '
import json, sys
try:
    sys.exit(0 if any(c.get("name") == "p5-email" for c in json.load(sys.stdin)) else 1)
except Exception:
    sys.exit(1)'
  }
  # Aucune règle évaluée en erreur (typiquement : mauvais uid de la source Prometheus).
  alert_rules_healthy() {
    grafana_api /api/prometheus/grafana/api/v1/rules | python3 -c '
import json, sys
try:
    rules = [r for g in json.load(sys.stdin)["data"]["groups"] for r in g["rules"]]
    evaluated = [r for r in rules if r.get("health") in ("ok", "nodata", "error")]
    sys.exit(0 if evaluated and not any(r["health"] == "error" for r in evaluated) else 1)
except Exception:
    sys.exit(1)'
  }

  check "${EXPECTED_RULES} règle(s) d'alerte chargée(s) par Grafana" \
    wait_until "chargement des règles" 120 alert_rules_loaded
  check "Point de contact « p5-email » présent" contact_point_exists
  check "Règles évaluées sans erreur (sinon vérifie l'uid de la source Prometheus)" \
    wait_until "première évaluation des règles" 180 alert_rules_healthy
fi

step "Bilan"
if (( FAILURES == 0 )); then
  ok "Toute la chaîne de mesure fonctionne."
else
  warn "${FAILURES} vérification(s) en échec : voir le guide, section « Vérifier que les données arrivent »."
  exit 1
fi

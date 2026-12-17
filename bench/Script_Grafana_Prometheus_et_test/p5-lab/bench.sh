#!/usr/bin/env bash
# =============================================================================
# bench.sh : benchmark, analyse et rapatriement des résultats  [S'EXÉCUTE SUR L'HÔTE]
#
# Enchaîne, depuis ton hôte et en une seule commande :
#   1. le benchmark sur lab-load (scripts/run_scenario.sh : 3 répétitions) ;
#   2. l'analyse (tableau, CSV, graphiques) sur lab-load ;
#   3. la copie (scp) des graphiques, et si tu le veux des résultats bruts, vers un
#      dossier de ton hôte que tu choisis ;
#   4. si tu le demandes, la suppression sur lab-load des fichiers copiés, pour ne pas
#      encombrer son dossier de résultats. Seuls les fichiers dont l'arrivée sur l'hôte
#      a été vérifiée (présence ET taille) sont supprimés.
#
# Pourquoi la copie part de l'hôte : c'est lui qui possède ta clé SSH. lab-load ne
# peut pas se connecter à ton hôte, et il ne faut pas y déposer ta clé privée.
#
# Prérequis : ./install.sh a été lancé (config.env existe, étape « load » faite).
#
# Usage :
#   ./bench.sh              # interactif (Entrée = valeur par défaut)
#   ./bench.sh --defaults   # aucune question : réutilise bench.env ou les défauts
#   ./bench.sh --help
#
# Choisir « aucun » comme scénario analyse et rapatrie les résultats déjà présents
# sur lab-load, sans relancer de test.
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${ROOT_DIR}/lib/common.sh"

ASSUME_DEFAULTS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--defaults) ASSUME_DEFAULTS=1; shift ;;
    -h|--help) sed -n '2,/^# =====/p' "${BASH_SOURCE[0]}" | sed '1d;$d;s/^# \{0,1\}//'; exit 0 ;;
    *) die "Option inconnue : $1 (voir --help)" ;;
  esac
done

[[ -f "${ROOT_DIR}/config.env" ]] || die "config.env introuvable : lance d'abord ./install.sh."
# shellcheck disable=SC1091
source "${ROOT_DIR}/config.env"
# Réponses de la dernière session : elles deviennent les défauts proposés.
[[ -f "${ROOT_DIR}/bench.env" ]] && source "${ROOT_DIR}/bench.env"   # shellcheck disable=SC1091

# --- Questions ---------------------------------------------------------------
step "Configuration du benchmark (Entrée = valeur par défaut entre crochets)"
ask BENCH_SCENARIO "Scénario : b1 (référence), b2 (saturation), b5 (autoscaling) ou aucun" "b2" \
  '^(b1|b2|b5|aucun)$' "Réponds b1, b2, b5 ou aucun."

if [[ "${BENCH_SCENARIO}" != "aucun" ]]; then
  ask BENCH_REPS  "Nombre de répétitions (le protocole en exige au moins 3)" "3" '^[1-9][0-9]*$' "Nombre entier positif."
  ask BENCH_PAUSE "Pause entre deux répétitions (secondes)" "60" '^[0-9]+$' "Nombre entier."
  ask BENCH_LABEL "Étiquette de la campagne, pour les graphiques (ex. limite CPU 0.5 ; vide = aucune)" ""
else
  BENCH_REPS=0; BENCH_PAUSE=0; BENCH_LABEL=""
fi
ask BENCH_REMOTE_DIR "Dossier des résultats sur lab-load" "~/p5/bench/results" '^(~|/)[^ ]*$' \
  "Chemin absolu ou commençant par ~, sans espace."
ask BENCH_FETCH "Rapatrier les résultats vers cet hôte à la fin ? (oui/non)" "oui" '^(oui|non)$' "Réponds oui ou non."
if [[ "${BENCH_FETCH}" == "oui" ]]; then
  ask BENCH_DEST "Dossier de destination sur l'hôte" "~/Documents/p5-lab/resultat_bench" '.+' "Un chemin est attendu."
  ask BENCH_RAW  "Rapatrier aussi les résultats bruts (JSON, CSV) en plus des images et du rapport PDF ? (oui/non)" "oui" \
    '^(oui|non)$' "Réponds oui ou non."
  ask BENCH_DELETE "Supprimer de lab-load les fichiers copiés avec succès ? (oui/non)" "non" \
    '^(oui|non)$' "Réponds oui ou non."
else
  BENCH_DELETE="non"   # rien n'est copié : rien ne doit être supprimé
fi

# --- Durée estimée -----------------------------------------------------------
case "${BENCH_SCENARIO}" in b1) PER_RUN=2 ;; b2) PER_RUN=10 ;; b5) PER_RUN=13 ;; *) PER_RUN=0 ;; esac
if (( BENCH_REPS > 0 )); then
  TOTAL=$(( BENCH_REPS * PER_RUN + (BENCH_REPS - 1) * BENCH_PAUSE / 60 ))
  info "Durée estimée : environ ${TOTAL} minute(s) (${BENCH_REPS} x ~${PER_RUN} min, plus les pauses)."
  info "Garde cette fenêtre ouverte : si la connexion SSH saute, le test s'arrête."
fi
if [[ "${ASSUME_DEFAULTS}" != "1" ]]; then
  read -r -p $'\n  Lancer ? [O/n] : ' go || go="n"
  [[ "${go:-O}" =~ ^[oOyY]?$ ]] || die "Abandon à ta demande."
fi

# --- Mémorisation des réponses ----------------------------------------------
{
  echo "# Généré par bench.sh : réponses de la dernière session."
  for v in BENCH_SCENARIO BENCH_REPS BENCH_PAUSE BENCH_LABEL BENCH_REMOTE_DIR BENCH_FETCH BENCH_DEST BENCH_RAW BENCH_DELETE; do
    [[ -n "${!v+x}" ]] && printf '%s=%q\n' "${v}" "${!v}"   # n'écrit que les variables définies
  done
} > "${ROOT_DIR}/bench.env"

# --- Connexion ---------------------------------------------------------------
build_ssh_opts load
LOAD_TARGET="$(ssh_target_for_role load "${LOAD_IP}")"
step "Vérification de lab-load (${LOAD_TARGET})"
ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${LOAD_TARGET}" 'test -x ~/p5/bench/run_scenario.sh && test -f ~/p5/bench/analyze.py' \
  || die "lab-load est injoignable ou les scripts de benchmark manquent (lance : ./install.sh --only load)."
ok "lab-load prêt."

# Dossier des résultats en chemin ABSOLU : on demande son $HOME à lab-load pour
# développer le ~ (évite toute ambiguïté dans les commandes distantes).
REMOTE_HOME="$(ssh "${SSH_OPTS[@]}" "${LOAD_TARGET}" 'printf %s "$HOME"')"
REMOTE_DIR="${BENCH_REMOTE_DIR/#\~/${REMOTE_HOME}}"
REMOTE_DIR="${REMOTE_DIR%/}"
[[ -z "${REMOTE_DIR}" ]] && REMOTE_DIR="/"   # « / » devient vide après le retrait du « / » final

# Garde-fou : on ne supprime jamais dans un dossier trop « haut » (/, /home, le $HOME...).
# Il faut au moins trois niveaux, comme /home/ubuntu/p5.
if [[ "${BENCH_DELETE}" == "oui" ]]; then
  SLASHES="${REMOTE_DIR//[^\/]/}"
  if [[ "${REMOTE_DIR}" == "${REMOTE_HOME}" ]] || (( ${#SLASHES} < 3 )); then
    die "Suppression refusée : ${REMOTE_DIR} est un dossier trop général.
    Choisis un sous-dossier dédié aux résultats (ex. ~/p5/bench/results)."
  fi
fi

# --- 1. Benchmark ------------------------------------------------------------
if [[ "${BENCH_SCENARIO}" != "aucun" ]]; then
  step "Benchmark ${BENCH_SCENARIO} : ${BENCH_REPS} répétition(s)"
  TTY_OPT=()
  [[ -t 0 ]] && TTY_OPT=(-t)          # terminal interactif : k6 affiche sa progression
  printf -v LABEL_Q '%q' "${BENCH_LABEL}"   # étiquette protégée pour le shell distant
  ssh "${SSH_OPTS[@]}" "${TTY_OPT[@]}" "${LOAD_TARGET}" \
    "cd ~/p5/bench && RESULTS_DIR=${REMOTE_DIR} CAMPAIGN_LABEL=${LABEL_Q} ./run_scenario.sh ${BENCH_SCENARIO} ${BENCH_REPS} ${BENCH_PAUSE}" \
    || die "Le benchmark s'est arrêté avec une erreur (voir les messages ci-dessus)."
fi

# --- 2. Analyse --------------------------------------------------------------
step "Analyse des résultats sur lab-load"
ssh "${SSH_OPTS[@]}" "${LOAD_TARGET}" "cd ~/p5/bench && python3 analyze.py --results ${REMOTE_DIR}" \
  || warn "L'analyse a signalé un problème (résultats absents ? voir le message)."

# --- 3. Rapatriement ---------------------------------------------------------
if [[ "${BENCH_FETCH}" == "oui" ]]; then
  DEST="${BENCH_DEST/#\~/$HOME}"        # remplace un ~ initial par $HOME
  step "Copie des résultats vers ${DEST}"
  mkdir -p "${DEST}"

  # Fichiers concernés : résultats (json, csv, png) au premier niveau du dossier, ou
  # seulement les images si les résultats bruts ne sont pas demandés. On les LISTE
  # AVANT la copie, avec leur taille : c'est cette liste, et elle seule, qui servira à
  # vérifier l'arrivée des fichiers puis à décider de ce qu'on peut supprimer.
  if [[ "${BENCH_RAW}" == "oui" ]]; then
    FIND_FILTER="\\( -name '*.json' -o -name '*.csv' -o -name '*.png' -o -name '*.pdf' -o -name 'rapport-bench.md' \\)"
  else
    FIND_FILTER="\\( -name '*.png' -o -name '*.pdf' -o -name 'rapport-bench.md' \\)"
  fi
  REMOTE_LIST="$(ssh "${SSH_OPTS[@]}" "${LOAD_TARGET}" \
    "find ${REMOTE_DIR} -maxdepth 1 -type f ${FIND_FILTER} -printf '%f\t%s\n'" 2>/dev/null || true)"

  COPY_OK=1
  if [[ "${BENCH_RAW}" == "oui" ]]; then
    scp "${SSH_OPTS[@]}" -r "${LOAD_TARGET}:${REMOTE_DIR}/." "${DEST}/" \
      || { COPY_OK=0; warn "La copie a échoué (dossier de résultats vide ?)."; }
  else
    # Images et rapport seulement : on copie exactement les fichiers listés plus haut.
    SOURCES=()
    while IFS=$'\t' read -r fname _; do
      [[ -n "${fname}" ]] && SOURCES+=("${LOAD_TARGET}:${REMOTE_DIR}/${fname}")
    done <<< "${REMOTE_LIST}"
    if (( ${#SOURCES[@]} == 0 )); then
      COPY_OK=0; warn "Aucune image ni rapport à copier (matplotlib installé sur lab-load ?)."
    else
      scp "${SSH_OPTS[@]}" "${SOURCES[@]}" "${DEST}/" \
        || { COPY_OK=0; warn "La copie a échoué."; }
    fi
  fi
  info "Contenu de ${DEST} :"
  ls -1 "${DEST}" | sed 's/^/      /'

  # --- 4. Suppression sur lab-load (optionnelle) -------------------------------
  if [[ "${BENCH_DELETE}" == "oui" ]]; then
    step "Nettoyage de lab-load (${REMOTE_DIR})"
    if (( COPY_OK == 0 )); then
      warn "La copie a échoué : rien n'est supprimé sur lab-load."
    else
      VERIFIED=(); UNVERIFIED=()
      while IFS=$'\t' read -r fname fsize; do
        [[ -z "${fname}" ]] && continue
        # Un fichier n'est « vérifié » que s'il existe sur l'hôte avec la même taille.
        if [[ -f "${DEST}/${fname}" && "$(stat -c %s "${DEST}/${fname}")" == "${fsize}" ]]; then
          VERIFIED+=("${fname}")
        else
          UNVERIFIED+=("${fname}")
        fi
      done <<< "${REMOTE_LIST}"

      if (( ${#VERIFIED[@]} == 0 )); then
        info "Aucun fichier à supprimer."
      else
        printf -v QUOTED '%q ' "${VERIFIED[@]}"     # noms protégés pour le shell distant
        ssh "${SSH_OPTS[@]}" "${LOAD_TARGET}" "cd ${REMOTE_DIR} && rm -f -- ${QUOTED}" \
          && ok "${#VERIFIED[@]} fichier(s) supprimé(s) de lab-load (copie vérifiée)." \
          || warn "La suppression a échoué sur lab-load."
      fi
      if (( ${#UNVERIFIED[@]} > 0 )); then
        warn "${#UNVERIFIED[@]} fichier(s) conservé(s) sur lab-load (copie non vérifiée) : ${UNVERIFIED[*]}"
      fi
    fi
    info "Pour comparer ces campagnes plus tard, analyse le dossier copié sur l'hôte :"
    info "  python3 bench/analyze.py --results ${DEST}"
  fi
fi

step "Terminé"

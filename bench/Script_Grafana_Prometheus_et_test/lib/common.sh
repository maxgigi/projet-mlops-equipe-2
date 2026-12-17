#!/usr/bin/env bash
# =============================================================================
# lib/common.sh : fonctions partagées par tous les scripts du projet P5.
#
# Ce fichier est « sourcé » (source lib/common.sh), il ne s'exécute pas seul.
# Le script qui le source doit AVANT définir la variable ROOT_DIR : le dossier
# racine du projet (celui qui contient install.sh, lib/, scripts/...).
# =============================================================================

# --- Couleurs (uniquement si la sortie est un vrai terminal) -----------------
if [[ -t 1 ]]; then
  C_BLUE=$'\033[1;34m'; C_GREEN=$'\033[1;32m'
  C_YELLOW=$'\033[1;33m'; C_RED=$'\033[1;31m'; C_RESET=$'\033[0m'
else
  C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_RESET=""
fi

# --- Messages ----------------------------------------------------------------
step() { printf '\n%s==> %s%s\n' "$C_BLUE" "$*" "$C_RESET"; }   # titre d'étape
info() { printf '    %s\n' "$*"; }                              # information
ok()   { printf '    %s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '    %s[ATTENTION]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[ERREUR]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

# --- Chargement de la configuration -----------------------------------------
# config.env est généré par install.sh et copié sur chaque VM : il contient
# toutes les valeurs choisies (namespaces, ports, versions...). Aucun secret.
load_config() {
  local file="${ROOT_DIR}/config.env"
  [[ -f "$file" ]] || die "Fichier de configuration introuvable : $file"
  # shellcheck disable=SC1090
  source "$file"
}

# --- Question avec valeur par défaut ----------------------------------------
# Usage : ask VARIABLE "Question" "valeur_par_défaut" ["regex"] ["message d'erreur"]
#
#  - Si l'utilisateur appuie sur Entrée sans rien taper : la valeur par défaut
#    est utilisée.
#  - Si la variable existe déjà (ex. chargée depuis un config.env précédent),
#    sa valeur devient le nouveau défaut proposé.
#  - Si ASSUME_DEFAULTS=1 (option --defaults) : aucune question n'est posée.
#  - Si une regex est fournie, la réponse doit la respecter, sinon on redemande.
ask() {
  local var="$1" question="$2" default="$3" regex="${4:-}"
  local errmsg="${5:-Valeur invalide, réessaie.}"
  local current="${!var:-$default}" answer

  while true; do
    if [[ "${ASSUME_DEFAULTS:-0}" == "1" ]]; then
      answer="$current"
    else
      read -r -p "  ${question} [${current:-vide}] : " answer || answer=""
      answer="${answer:-$current}"
    fi

    if [[ -z "$regex" || "$answer" =~ $regex ]]; then
      break
    fi
    [[ "${ASSUME_DEFAULTS:-0}" == "1" ]] && die "Valeur par défaut invalide pour ${var} : '${answer}'"
    warn "$errmsg"
  done

  printf -v "$var" '%s' "$answer"   # affecte la réponse à la variable nommée
}

# --- Attente active ----------------------------------------------------------
# Usage : wait_until "description" délai_max_en_secondes commande [args...]
# Relance la commande toutes les 5 s jusqu'à ce qu'elle réussisse.
# Retourne 0 en cas de succès, 1 si le délai est dépassé.
wait_until() {
  local desc="$1" timeout="$2"; shift 2
  local elapsed=0
  info "Attente : ${desc} (max ${timeout}s)..."
  until "$@" >/dev/null 2>&1; do
    if (( elapsed >= timeout )); then
      return 1
    fi
    sleep 5
    elapsed=$(( elapsed + 5 ))
  done
  return 0
}

# --- Vérification d'un NodePort ----------------------------------------------
# Un NodePort est unique dans TOUT le cluster (pas seulement dans un namespace).
# Si une ancienne installation occupe déjà le port, kubectl refuse le Service
# avec « provided port is already allocated », sans dire qui l'utilise.

# nodeport_owner <port> : affiche « namespace/service » qui utilise ce NodePort
# (rien si le port est libre).
nodeport_owner() {
  kubectl get svc -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{range .spec.ports[*]}{.nodePort}{" "}{end}{"\n"}{end}' \
    | awk -v port="$1" '{ for (i = 2; i <= NF; i++) if ($i == port) { print $1; exit } }'
}

# require_nodeport_free <port> <namespace> <service> : s'arrête avec un message
# clair si le port est occupé par un AUTRE service que <namespace>/<service>
# (relancer le script sur son propre Service reste donc possible).
require_nodeport_free() {
  local port="$1" ns="$2" svc="$3" owner
  owner="$(nodeport_owner "${port}")"
  if [[ -n "${owner}" && "${owner}" != "${ns}/${svc}" ]]; then
    die "Le NodePort ${port} est déjà utilisé par le service ${owner}.
    Pour le libérer :  kubectl -n ${owner%%/*} delete svc ${owner##*/}
    (ou supprime tout son namespace si c'est une ancienne installation).
    Sinon, relance install.sh avec un autre port (réglages avancés)."
  fi
}

# --- Options SSH -------------------------------------------------------------
# ssh_user_for_role <k8s|load> : renvoie l'utilisateur dédié si défini,
# sinon SSH_USER (comportement historique commun aux deux machines).
ssh_user_for_role() {
  local role="$1" dedicated_user=""
  case "${role}" in
    k8s)  dedicated_user="${K8S_SSH_USER:-}" ;;
    load) dedicated_user="${LOAD_SSH_USER:-}" ;;
    *) die "Rôle SSH inconnu : ${role} (attendu : k8s ou load)." ;;
  esac
  # Une valeur '-' dans un ancien config.env est également considérée comme vide.
  [[ "${dedicated_user}" == "-" ]] && dedicated_user=""
  printf '%s' "${dedicated_user:-${SSH_USER:-ubuntu}}"
}

# ssh_target_for_role <k8s|load> <ip> : construit utilisateur@adresse.
ssh_target_for_role() {
  local role="$1" ip="$2" user
  user="$(ssh_user_for_role "${role}")"
  printf '%s@%s' "${user}" "${ip}"
}

# ssh_key_for_role <k8s|load|shared> : renvoie la clé dédiée si elle est définie,
# sinon la clé commune SSH_KEY. Les champs dédiés vides restent donc facultatifs.
ssh_key_for_role() {
  local role="$1" key=""
  case "${role}" in
    k8s)  key="${K8S_SSH_KEY:-}" ;;
    load) key="${LOAD_SSH_KEY:-}" ;;
    shared) key="" ;;
    *) die "Rôle SSH inconnu : ${role} (attendu : k8s, load ou shared)." ;;
  esac
  printf '%s' "${key:-${SSH_KEY:-}}"
}

# expand_ssh_key_path <chemin> : développe un ~ initial sans évaluer le chemin.
expand_ssh_key_path() {
  local path="$1"
  printf '%s' "${path/#\~/$HOME}"
}

# build_ssh_opts <k8s|load|shared> : remplit SSH_OPTS pour la machine concernée.
# Une clé dédiée vide utilise SSH_KEY (comportement historique par défaut).
#   - accept-new : accepte l'empreinte d'une VM inconnue la 1re fois, la vérifie ensuite ;
#   - ServerAliveInterval : garde la connexion ouverte pendant les longs benchmarks ;
#   - IdentitiesOnly : n'essaie QUE la clé désignée (pas toutes celles de l'agent).
build_ssh_opts() {
  local role="${1:-shared}" key dedicated_key=""
  SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10
            -o ServerAliveInterval=30)
  case "${role}" in
    k8s) dedicated_key="${K8S_SSH_KEY:-}" ;;
    load) dedicated_key="${LOAD_SSH_KEY:-}" ;;
    shared) ;;
    *) die "Rôle SSH inconnu : ${role}." ;;
  esac
  key="$(ssh_key_for_role "${role}")"
  key="$(expand_ssh_key_path "${key}")"
  if [[ -n "${key}" ]]; then
    if [[ -f "${key}" ]]; then
      SSH_OPTS+=(-i "${key}" -o IdentitiesOnly=yes)
    elif [[ -n "${dedicated_key}" ]]; then
      die "Clé SSH dédiée à ${role} introuvable : ${key}. Vérifie config.env."
    else
      # Compatibilité historique : SSH_KEY absent laisse OpenSSH utiliser
      # ses identités par défaut ou celles déjà chargées dans ssh-agent.
      warn "Clé SSH commune introuvable (${key}) : les identités SSH par défaut seront utilisées."
    fi
  fi
}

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

# --- Détection et résolution du type de cluster Kubernetes ------------------
# K8S_MODE=auto (défaut) détecte un cluster déjà présent ; k3s n'est installé
# que si aucune distribution Kubernetes préexistante n'est détectée.
# K8S_MODE=existing utilise le cluster existant sans toucher au service kubelet,
# containerd, aux fichiers /etc/kubernetes ou aux règles réseau du cluster.
is_kubeadm_control_plane() {
  # Marqueurs propres au control-plane kubeadm.
  { [[ -s /etc/kubernetes/admin.conf ]] || sudo -n test -s /etc/kubernetes/admin.conf 2>/dev/null; } \
    || { [[ -f /etc/kubernetes/manifests/kube-apiserver.yaml ]] \
      || sudo -n test -f /etc/kubernetes/manifests/kube-apiserver.yaml 2>/dev/null; }
}

is_kubeadm_node() {
  # Détecter aussi un worker kubeadm : kubelet.conf/bootstrap-kubelet.conf et
  # l'unité kubelet suffisent à interdire l'installation d'une seconde distro.
  is_kubeadm_control_plane \
    || { [[ -s /etc/kubernetes/kubelet.conf ]] || sudo -n test -s /etc/kubernetes/kubelet.conf 2>/dev/null; } \
    || { [[ -s /etc/kubernetes/bootstrap-kubelet.conf ]] || sudo -n test -s /etc/kubernetes/bootstrap-kubelet.conf 2>/dev/null; }
}

is_rke2_control_plane() {
  [[ -s /etc/rancher/rke2/rke2.yaml ]] \
    || systemctl is-active --quiet rke2-server 2>/dev/null
}

is_rke2_node() {
  is_rke2_control_plane || systemctl is-active --quiet rke2-agent 2>/dev/null
}

is_k3s_service_active() {
  local state="" listener=""
  # Un service en état "activating" peut déjà avoir lancé k3s-server et
  # réservé 6443, même si `systemctl is-active` ne le considère pas encore actif.
  state="$(systemctl show k3s --property=ActiveState --value 2>/dev/null || true)"
  [[ "${state}" =~ ^(active|activating|reloading)$ ]] && return 0
  if command -v ss >/dev/null 2>&1; then
    # Utiliser sudo pour obtenir le nom du processus même si k3s-server tourne
    # sous root et que l'utilisateur SSH ne peut pas voir son PID.
    listener="$(sudo -n ss -H -ltnp 'sport = :6443' 2>/dev/null || ss -H -ltnp 'sport = :6443' 2>/dev/null || true)"
    [[ "${listener}" =~ k3s-server|k3s ]] && return 0
  fi
  systemctl is-active --quiet k3s 2>/dev/null
}

has_working_user_kubeconfig() {
  command -v kubectl >/dev/null 2>&1 \
    && [[ -s "${HOME}/.kube/config" ]] \
    && KUBECONFIG="${HOME}/.kube/config" kubectl get nodes --request-timeout=5s >/dev/null 2>&1
}

resolve_k8s_mode() {
  local requested="${K8S_MODE:-auto}"
  local kubeadm_present=0 rke2_present=0 k3s_active=0 kubeconfig_works=0

  is_kubeadm_node && kubeadm_present=1
  is_rke2_node && rke2_present=1
  is_k3s_service_active && k3s_active=1
  has_working_user_kubeconfig && kubeconfig_works=1

  if (( kubeadm_present == 1 || rke2_present == 1 )) && (( k3s_active == 1 )); then
    die "Conflit Kubernetes détecté : un nœud kubeadm/RKE2 existe déjà ET le service k3s est actif.
    Le projet refuse de lancer deux distributions sur la même machine.
    Si k3s a été installé par erreur sur ce control-plane, arrête-le sans lancer son script de désinstallation :
      cd ~/p5-lab && bash scripts/00_recover_kubeadm_k3s_collision.sh
    (ou, sans le script : sudo systemctl disable --now k3s)
    Puis vérifie que l'API du cluster existant revient :
      sudo ss -ltnp | grep ':6443'
      kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes
    Ne lance PAS k3s-uninstall.sh sur un control-plane kubeadm : il peut modifier les règles CNI/iptables du cluster partagé."
  fi

  case "${requested}" in
    existing)
      K8S_EFFECTIVE_MODE="existing"
      ;;
    k3s)
      if (( kubeadm_present == 1 || rke2_present == 1 )); then
        die "K8S_MODE=k3s a été demandé, mais un nœud kubeadm/RKE2 existe déjà. Passe K8S_MODE=existing ou auto. Aucun composant Kubernetes n'a été modifié."
      fi
      K8S_EFFECTIVE_MODE="k3s"
      ;;
    auto)
      if (( kubeadm_present == 1 || rke2_present == 1 )); then
        K8S_EFFECTIVE_MODE="existing"
      elif (( k3s_active == 1 )); then
        K8S_EFFECTIVE_MODE="k3s"
      elif (( kubeconfig_works == 1 )); then
        K8S_EFFECTIVE_MODE="existing"
      elif [[ -s /etc/rancher/k3s/k3s.yaml ]] || command -v k3s >/dev/null 2>&1; then
        K8S_EFFECTIVE_MODE="k3s"
      else
        K8S_EFFECTIVE_MODE="k3s"
      fi
      ;;
    *)
      die "K8S_MODE invalide : '${requested}' (valeurs : auto, existing, k3s)."
      ;;
  esac
  printf '%s' "${K8S_EFFECTIVE_MODE}"
}

load_k8s_mode() {
  local mode_file="${HOME}/p5/k8s/cluster-mode.env"
  if [[ -s "${mode_file}" ]]; then
    # shellcheck disable=SC1090
    source "${mode_file}"
    [[ "${K8S_EFFECTIVE_MODE:-}" == "existing" || "${K8S_EFFECTIVE_MODE:-}" == "k3s" ]] \
      || die "Fichier de mode Kubernetes invalide : ${mode_file}"
    printf '%s' "${K8S_EFFECTIVE_MODE}"
  else
    resolve_k8s_mode
  fi
}


# ensure_p5_namespace <namespace> <purpose>
# Crée un namespace dédié P5 ou vérifie qu'un namespace existant est déjà
# identifié comme appartenant à P5. Refuse d'adopter un namespace occupé par
# un autre pôle afin d'éviter tout écrasement accidentel.
ensure_p5_namespace() {
  local ns="$1" purpose="$2" owner="" existing_resources=""
  [[ -n "${ns}" && -n "${purpose}" ]] || die "ensure_p5_namespace attend un namespace et un rôle."

  if kubectl get namespace "${ns}" >/dev/null 2>&1; then
    owner="$(kubectl -n "${ns}" get configmap p5-project-ownership \
      -o jsonpath='{.data.owner}' 2>/dev/null || true)"
    if [[ "${owner}" == "p5-lab" ]]; then
      ok "Namespace ${ns} déjà identifié comme appartenant à P5."
    elif [[ -n "${owner}" ]]; then
      die "Le namespace ${ns} porte déjà un marqueur d'appartenance différent de P5 (${owner}). Choisis un namespace dédié."
    else
      existing_resources="$(kubectl -n "${ns}" get pods,deployments,statefulsets,daemonsets,jobs,cronjobs,services,persistentvolumeclaims,ingresses,configmaps \
        -o name 2>/dev/null | grep -v '^configmap/kube-root-ca.crt$' || true)"
      if [[ -n "${existing_resources}" ]]; then
        die "Le namespace ${ns} existe déjà et contient des ressources qui ne sont pas identifiées comme P5 :
${existing_resources}
    Pour préserver les autres pôles, choisis un namespace dédié (par défaut : p5-lab ou p5-monitoring). Aucun objet n'a été modifié."
      fi
    fi
  else
    kubectl create namespace "${ns}"
    ok "Namespace ${ns} créé."
  fi

  kubectl -n "${ns}" create configmap p5-project-ownership \
    --from-literal=owner=p5-lab \
    --from-literal=purpose="${purpose}" \
    --dry-run=client -o yaml | kubectl apply -f -
}

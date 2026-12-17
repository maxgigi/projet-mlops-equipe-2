#!/usr/bin/env bash
# =============================================================================
# install.sh : script principal du lab P5                   [S'EXÉCUTE SUR L'HÔTE]
#
# Il automatise tout le « Guide pas à pas : ta machine de test P5 » :
#   1. pose les questions de configuration (Entrée = valeur par défaut) ;
#   2. vérifie la connexion SSH vers lab-k8s et lab-load ;
#   3. copie ce dossier sur les deux VM ;
#   4. appelle les scripts d'étape, dans l'ordre :
#        base       -> scripts/10_base_k8s.sh        (lab-k8s)  cluster existant ou k3s, Helm
#        app        -> scripts/20_deploy_app.sh      (lab-k8s)  appli témoin
#        monitoring -> scripts/30_monitoring.sh      (lab-k8s)  Prometheus, Grafana
#        load       -> scripts/40_load_generator.sh  (lab-load) k6
#        verify     -> scripts/50_verify.sh          (lab-k8s)  contrôle de la chaîne
#
# Prérequis : les deux VM existent et sont démarrées. En mode interactif,
# l'accès SSH par clé peut être amorcé via ssh-copy-id si l'authentification
# SSH par mot de passe est autorisée sur les VM.
#
# Usage :
#   ./install.sh                       # interactif, tout installer
#   ./install.sh --defaults            # aucune question, valeurs par défaut
#   ./install.sh --only app,monitoring # ne relancer que certaines étapes
#   ./install.sh --help
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${ROOT_DIR}/lib/common.sh"

ASSUME_DEFAULTS=0
CLEAN=0
ALL_STEPS="base app monitoring load verify"
STEPS="${ALL_STEPS}"

usage() {
  cat <<'EOF'
Usage : ./install.sh [options]

  (aucune option)      mode interactif, installe tout
  -y, --defaults       aucune question, valeurs par défaut (ou config.env existant)
  --only étape,étape   ne lance que certaines étapes parmi :
                       base, app, monitoring, load, verify
  --clean              retire les composants P5 ; protège un cluster Kubernetes existant
  -h, --help           affiche cette aide

En mode interactif, install.sh propose aussi d'ajouter les clés publiques SSH
sur 1 ou 2 VM avec ssh-copy-id si l'accès par clé n'est pas encore configuré.

Exemples :
  ./install.sh
  ./install.sh --defaults
  ./install.sh --only app,monitoring
  ./install.sh --clean
EOF
}

# --- Lecture des options -----------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--defaults) ASSUME_DEFAULTS=1; shift ;;
    --clean) CLEAN=1; shift ;;
    --only)
      [[ $# -ge 2 ]] || die "--only attend une liste (ex. --only app,monitoring)"
      STEPS="${2//,/ }"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Option inconnue : $1 (voir --help)" ;;
  esac
done
for s in ${STEPS}; do
  [[ " ${ALL_STEPS} " == *" ${s} "* ]] || die "Étape inconnue : '${s}'. Valeurs possibles : ${ALL_STEPS}"
done
should_run() { [[ " ${STEPS} " == *" $1 "* ]]; }

# Si une configuration précédente existe, ses valeurs deviennent les défauts.
if [[ -f "${ROOT_DIR}/config.env" ]]; then
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/config.env"
  info "Configuration précédente trouvée : ses valeurs sont proposées par défaut."
fi

# --- Expressions de validation des réponses ---------------------------------
RE_DNS='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'                    # nom Kubernetes valide
RE_IP='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
RE_USER='^[a-z_][a-z0-9_-]*$'
RE_NODEPORT='^(3[01][0-9]{3}|32[0-6][0-9]{2}|327[0-5][0-9]|3276[0-7])$'   # 30000-32767
RE_PORT='^[0-9]{2,5}$'
RE_INT='^[0-9]+$'
RE_CPU='^([0-9]+m|[0-9]+(\.[0-9]+)?)$'                       # 250m, 1, 0.5
RE_MEM='^[0-9]+(Mi|Gi)$'                                      # 256Mi, 1Gi
RE_TAG='^[A-Za-z0-9_.-]+$'
RE_K3S='^(v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+)?$'             # vide ou v1.30.5+k3s1
RE_K8S_MODE='^(auto|existing|k3s)$'
RE_REGISTRY='^$|^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?(/[A-Za-z0-9._/-]+)?$'
RE_OPTIONAL_DNS='^$|^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
RE_RETENTION='^[0-9]+[smhdwy]$'                               # 2d, 12h...
RE_YESNO='^(oui|non)$'
RE_INTERVAL='^[0-9]+[sm]$'                                     # 15s, 1m
RE_EMAIL="^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}$"
RE_SMTP_HOST='^[A-Za-z0-9.-]+:[0-9]{2,5}$'                    # serveur:port
RE_TLS='^(MandatoryStartTLS|OpportunisticStartTLS|NoStartTLS)$'
RE_NOSPACE='^[^ ]*$'                                          # sans espace (peut être vide)
RE_SMTP_USER='^[A-Za-z0-9._%+@-]*$'                         # valeur YAML sûre (peut être vide)
RE_UID='^[A-Za-z0-9_-]+$'

# Variables enregistrées dans config.env (aucune ne contient de secret).
CONFIG_VARS=(SSH_USER K8S_SSH_USER LOAD_SSH_USER SSH_KEY K8S_SSH_KEY LOAD_SSH_KEY K8S_IP LOAD_IP
  K8S_MODE K8S_KUBECONFIG_SOURCE APP_IMAGE_REGISTRY APP_IMAGE_PULL_SECRET
  APP_NAMESPACE MONITORING_NAMESPACE APP_NAME IMAGE_TAG NODE_PORT K3S_VERSION CPU_REQUEST CPU_LIMIT MEM_REQUEST
  MEM_LIMIT HPA_MIN HPA_MAX HPA_CPU_TARGET PROM_RETENTION GRAFANA_PORT PROM_PORT
  MAILPIT_ENABLED MAILPIT_NODE_PORT SMTP_FROM MAILPIT_MEM_LIMIT
  PROM_CPU_REQUEST PROM_MEM_REQUEST PROM_MEM_LIMIT APP_SCRAPE_INTERVAL
  ALERTMANAGER_ENABLED PERSISTENCE_ENABLED PROM_STORAGE_SIZE GRAFANA_STORAGE_SIZE
  ALERTING_ENABLED ALERT_EMAIL ALERT_SMTP_REAL SMTP_HOST SMTP_USER SMTP_TLS PROM_DATASOURCE_UID)

# --- Préparation facultative de l'accès SSH par clé -------------------------
# ssh-copy-id utilise l'authentification SSH par mot de passe déjà activée sur
# la VM, demande le mot de passe de façon interactive, puis ajoute UNIQUEMENT
# la clé publique dans ~/.ssh/authorized_keys. Aucun mot de passe n'est stocké.
ensure_ssh_public_key() {
  local role="$1" private_key="$2" comment="$3" public_key tmp
  [[ -n "${private_key}" ]] || die "Aucune clé privée définie pour ${role}. Renseigne SSH_KEY ou la clé dédiée dans config.env."
  private_key="$(expand_ssh_key_path "${private_key}")"
  public_key="${private_key}.pub"

  if [[ ! -f "${private_key}" ]]; then
    mkdir -p "$(dirname "${private_key}")"
    echo
    warn "La clé privée ${private_key} n'existe pas encore."
    local create_key="n"
    read -r -p "  Créer une clé Ed25519 à cet emplacement avec ssh-keygen ? [O/n] : " create_key || create_key="n"
    [[ "${create_key:-O}" =~ ^[oOyY]$ ]] || die "Création de clé annulée. Aucune clé n'a été envoyée."
    ssh-keygen -t ed25519 -f "${private_key}" -C "${comment}"
    chmod 600 "${private_key}"
  fi

  if [[ ! -f "${public_key}" ]]; then
    info "Fichier public absent : extraction de la clé publique depuis la clé privée."
    tmp="${public_key}.tmp.$$"
    ssh-keygen -y -f "${private_key}" > "${tmp}" \
      || { rm -f "${tmp}"; die "Impossible de dériver la clé publique de ${private_key}."; }
    chmod 644 "${tmp}"
    mv "${tmp}" "${public_key}"
  fi
  [[ -s "${public_key}" ]] || die "Clé publique vide : ${public_key}"

  # Les vérifications SSH suivantes utilisent BatchMode=yes. Si la clé est
  # protégée par une phrase de passe, elle doit donc être chargée dans ssh-agent.
  if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
    local agent_status=0 fingerprint
    ssh-add -l >/dev/null 2>&1 || agent_status=$?
    if (( agent_status <= 1 )); then
      fingerprint="$(ssh-keygen -lf "${public_key}" | awk '{print $2}')"
      if ! ssh-add -l 2>/dev/null | awk '{print $2}' | grep -Fqx "${fingerprint}"; then
        ssh-add "${private_key}" || die "Impossible de charger ${private_key} dans ssh-agent. Vérifie sa phrase de passe."
      fi
    else
      warn "ssh-agent injoignable. Si ${private_key} est protégée par une phrase de passe, lance ssh-add avant l'installation."
    fi
  else
    warn "Aucun ssh-agent détecté. Une clé protégée par une phrase de passe devra être chargée avec ssh-add avant les vérifications SSH."
  fi

  printf '%s' "${public_key}"
}

bootstrap_ssh_access() {
  # --defaults reste non interactif : les accès doivent déjà être configurés.
  if [[ "${ASSUME_DEFAULTS}" == "1" ]]; then
    info "Mode --defaults : aucune configuration SSH interactive (accès par clé supposé déjà prêt)."
    return 0
  fi

  local role ip user key public_key target
  ask SSH_ACCESS_READY \
    "Les machines cibles disposent-elles déjà d'un accès SSH par clé depuis cet ordinateur ? (oui/non)" \
    "oui" "${RE_YESNO}" "Réponds oui ou non."
  if [[ "${SSH_ACCESS_READY}" == "oui" ]]; then
    info "Accès SSH par clé déjà configuré : passage à la configuration habituelle des machines."
    return 0
  fi

  ask SSH_CONFIGURE_ACCESS \
    "Configurer automatiquement l'accès SSH par clé avec ssh-copy-id ? (oui/non)" \
    "oui" "${RE_YESNO}" "Réponds oui ou non."
  if [[ "${SSH_CONFIGURE_ACCESS}" != "oui" ]]; then
    warn "Configuration SSH ignorée. La vérification SSH normale sera effectuée plus tard et échouera si aucune clé n'est déjà autorisée."
    return 0
  fi

  command -v ssh-copy-id >/dev/null 2>&1 || die \
    "ssh-copy-id est requis. Installe le client OpenSSH (Ubuntu/Debian : sudo apt install openssh-client), puis relance install.sh."
  ask SSH_BOOTSTRAP_COUNT \
    "Combien de machines veux-tu configurer maintenant ? (1 ou 2)" "2" \
    '^[12]$' "Choisis 1 ou 2 : le projet comporte lab-k8s et lab-load."

  local i default_role role_var ip_default ip_var
  for i in $(seq 1 "${SSH_BOOTSTRAP_COUNT}"); do
    if (( i == 1 )); then default_role="lab-k8s"; else
      if [[ "${SSH_BOOTSTRAP_ROLE_1:-lab-k8s}" == "lab-k8s" ]]; then default_role="lab-load"; else default_role="lab-k8s"; fi
    fi
    while true; do
      ask "SSH_BOOTSTRAP_ROLE_${i}" "Machine ${i} (lab-k8s ou lab-load)" "${default_role}" \
        '^(lab-k8s|lab-load)$' "Choisis lab-k8s ou lab-load."
      role_var="SSH_BOOTSTRAP_ROLE_${i}"
      role="${!role_var}"
      if (( i == 2 )) && [[ "${role}" == "${SSH_BOOTSTRAP_ROLE_1}" ]]; then
        warn "lab-k8s et lab-load doivent être sélectionnées une seule fois chacune."
        if [[ "${SSH_BOOTSTRAP_ROLE_1}" == "lab-k8s" ]]; then default_role="lab-load"; else default_role="lab-k8s"; fi
        printf -v "${role_var}" '%s' "${default_role}"
        continue
      fi
      break
    done

    ip_default=""
    if [[ "${role}" == "lab-k8s" ]]; then ip_default="${K8S_IP:-192.168.122.50}"; else ip_default="${LOAD_IP:-192.168.122.51}"; fi
    ask "SSH_BOOTSTRAP_IP_${i}" "Adresse IP de ${role}" "${ip_default}" "${RE_IP}" "Adresse IPv4 attendue."
    ip_var="SSH_BOOTSTRAP_IP_${i}"
    ip="${!ip_var}"

    if [[ "${role}" == "lab-k8s" ]]; then
      key="$(ssh_key_for_role k8s)"
      user="$(ssh_user_for_role k8s)"
    else
      key="$(ssh_key_for_role load)"
      user="$(ssh_user_for_role load)"
    fi
    public_key="$(ensure_ssh_public_key "${role}" "${key}" "p5-lab-${role}")"
    target="${user}@${ip}"

    step "Ajout de la clé publique sur ${target}"
    info "La commande suivante va demander le mot de passe SSH du compte ${user} sur la VM."
    info "Seule la clé publique ${public_key} sera ajoutée dans ~/.ssh/authorized_keys."
    ssh-copy-id -i "${public_key}" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "${target}" \
      || die "ssh-copy-id a échoué pour ${target}. Vérifie le mot de passe SSH et que l'authentification par mot de passe est autorisée sur la VM."

    if [[ "${role}" == "lab-k8s" ]]; then K8S_IP="${ip}"; else LOAD_IP="${ip}"; fi
    ok "Accès par clé configuré pour ${target}."
  done
}

# --- 1. Questions ------------------------------------------------------------
collect_config() {
  step "Configuration (Entrée = valeur par défaut entre crochets)"

  echo; info "-- Connexion aux machines --"
  : "${K8S_SSH_USER:=}" "${LOAD_SSH_USER:=}" "${K8S_SSH_KEY:=}" "${LOAD_SSH_KEY:=}"
  ask SSH_USER "Utilisateur SSH commun (utilisé par défaut pour les deux VM)" "ubuntu" "${RE_USER}"
  ask K8S_SSH_USER "Utilisateur SSH dédié à lab-k8s (Entrée = conserver ; '-' = utiliser SSH_USER)" "" '^(-|[a-z_][a-z0-9_-]*)?$' \
    "Utilisateur Linux invalide. Utilise lettres minuscules, chiffres, '_' ou '-'."
  [[ "${K8S_SSH_USER}" == "-" ]] && K8S_SSH_USER=""
  ask LOAD_SSH_USER "Utilisateur SSH dédié à lab-load (Entrée = conserver ; '-' = utiliser SSH_USER)" "" '^(-|[a-z_][a-z0-9_-]*)?$' \
    "Utilisateur Linux invalide. Utilise lettres minuscules, chiffres, '_' ou '-'."
  [[ "${LOAD_SSH_USER}" == "-" ]] && LOAD_SSH_USER=""
  ask SSH_KEY  "Clé privée SSH commune (clé utilisée par défaut pour les deux VM)" "~/.ssh/key/id_ed25519"
  ask K8S_SSH_KEY "Clé privée dédiée à lab-k8s (vide = utiliser SSH_KEY ; '-' = réinitialiser)" "" "${RE_NOSPACE}"
  [[ "${K8S_SSH_KEY}" == "-" ]] && K8S_SSH_KEY=""
  ask LOAD_SSH_KEY "Clé privée dédiée à lab-load (vide = utiliser SSH_KEY ; '-' = réinitialiser)" "" "${RE_NOSPACE}"
  [[ "${LOAD_SSH_KEY}" == "-" ]] && LOAD_SSH_KEY=""

  # Question posée à chaque lancement interactif. Si l'accès n'existe pas encore,
  # l'utilisateur peut amorcer une ou deux VM avant la configuration habituelle.
  bootstrap_ssh_access

  ask K8S_IP   "IP de lab-k8s (cluster)" "192.168.122.50" "${RE_IP}" "Adresse IPv4 attendue."
  ask LOAD_IP  "IP de lab-load (générateur de charge)" "192.168.122.51" "${RE_IP}" "Adresse IPv4 attendue."

  echo; info "-- Type de cluster Kubernetes --"
  : "${K8S_MODE:=auto}" "${K8S_KUBECONFIG_SOURCE:=}" "${APP_IMAGE_REGISTRY:=}" "${APP_IMAGE_PULL_SECRET:=}"
  ask K8S_MODE "Mode Kubernetes (auto = détecter ; existing = réutiliser ; k3s = installer k3s)" "auto" "${RE_K8S_MODE}" \
    "Choisis auto, existing ou k3s. auto détecte kubeadm/RKE2/k3s avant toute installation."
  ask K8S_KUBECONFIG_SOURCE "Chemin du kubeconfig existant (vide = détection automatique, ex. /etc/kubernetes/admin.conf)" "${K8S_KUBECONFIG_SOURCE}" "${RE_NOSPACE}" \
    "Chemin sans espace, absolu ou commençant par ~."
  ask APP_IMAGE_REGISTRY "Registre d'images HTTPS accessible par TOUS les nœuds (obligatoire en cluster existing ; ex. registry.example.org/p5 ; vide = aucun)" "${APP_IMAGE_REGISTRY}" "${RE_REGISTRY}" \
    "Format attendu sans https://, ex. registry.example.org/p5. Configure aussi docker/podman login si nécessaire."
  ask APP_IMAGE_PULL_SECRET "Secret Kubernetes imagePullSecret facultatif (vide si registre public)" "${APP_IMAGE_PULL_SECRET}" "${RE_OPTIONAL_DNS}" \
    "Nom DNS Kubernetes du Secret déjà créé dans le namespace P5 de l'application."

  echo; info "-- Noms Kubernetes --"
  # En mode auto/existing, préférer des namespaces P5 dédiés : les valeurs
  # historiques "test" et "monitoring" peuvent déjà appartenir à d'autres pôles.
  local app_ns_default="${APP_NAMESPACE:-p5-lab}"
  local monitoring_ns_default="${MONITORING_NAMESPACE:-p5-monitoring}"
  if [[ "${K8S_MODE}" != "k3s" ]]; then
    if [[ -z "${app_ns_default}" || "${app_ns_default}" == "test" || "${app_ns_default}" == "models" ]]; then
      app_ns_default="p5-lab"
      APP_NAMESPACE="${app_ns_default}"
    fi
    if [[ -z "${monitoring_ns_default}" || "${monitoring_ns_default}" == "monitoring" ]]; then
      monitoring_ns_default="p5-monitoring"
      MONITORING_NAMESPACE="${monitoring_ns_default}"
    fi
  fi
  ask APP_NAMESPACE        "Namespace dédié à l'appli P5" "${app_ns_default}" "${RE_DNS}" \
    "Minuscules, chiffres et tirets uniquement (ex. p5-lab)."
  ask MONITORING_NAMESPACE "Namespace dédié au monitoring P5" "${monitoring_ns_default}" "${RE_DNS}" \
    "Minuscules, chiffres et tirets uniquement (ex. p5-monitoring)."
  [[ "${APP_NAMESPACE}" != "${MONITORING_NAMESPACE}" ]] \
    || die "L'application et le monitoring doivent utiliser deux namespaces distincts pour éviter les collisions."
  ask APP_NAME             "Nom de l'appli / du modèle" "housing-sklearn" "${RE_DNS}" \
    "Minuscules, chiffres et tirets uniquement."
  ask NODE_PORT            "Port d'accès à l'appli (NodePort 30000-32767)" "30080" "${RE_NODEPORT}" \
    "Un NodePort doit être compris entre 30000 et 32767."
  ask MAILPIT_ENABLED      "Installer Mailpit (SMTP de test pour les alertes Grafana) ? (oui/non)" "oui" "${RE_YESNO}" \
    "Réponds par oui ou non."

  # Valeurs par défaut des réglages d'alerte, posées AVANT les questions : sans elles,
  # un « non » aux alertes laisserait ces variables non définies (set -u) et les
  # questions sur le SMTP réel liraient des variables inexistantes.
  : "${ALERT_EMAIL:=alertes@p5.local}" "${ALERT_SMTP_REAL:=non}" "${SMTP_HOST:=}" "${SMTP_USER:=}"
  : "${SMTP_TLS:=MandatoryStartTLS}" "${SMTP_FROM:=grafana@p5.local}" "${PROM_DATASOURCE_UID:=prometheus}"

  echo; info "-- Alertes --"
  ask ALERTING_ENABLED "Créer les règles d'alerte et le point de contact Grafana (fichier monitoring/alerting/alert-rules.yaml) ? (oui/non)" \
    "oui" "${RE_YESNO}" "Réponds par oui ou non."
  SMTP_PASSWORD_INPUT=""   # mot de passe SMTP : gardé en mémoire seulement, jamais écrit dans config.env
  if [[ "${ALERTING_ENABLED}" == "oui" ]]; then
    PREVIOUS_ALERT_EMAIL="${ALERT_EMAIL}"
    PREVIOUS_ALERT_SMTP_REAL="${ALERT_SMTP_REAL}"
    ask ALERT_EMAIL "Adresse e-mail qui reçoit les alertes (alertes@p5.local = boîte de test Mailpit)" \
      "alertes@p5.local" "${RE_EMAIL}" "Adresse de la forme nom@domaine."
    # Si l'adresse vient de changer, le choix du serveur suit : une adresse réelle
    # propose « vrai serveur SMTP », l'adresse fictive propose Mailpit. Si elle est
    # inchangée, on garde le choix déjà enregistré.
    if [[ "${ALERT_EMAIL}" != "${PREVIOUS_ALERT_EMAIL}" ]]; then
      if [[ "${ALERT_EMAIL}" == *@p5.local ]]; then ALERT_SMTP_REAL="non"; else ALERT_SMTP_REAL="oui"; fi
    fi
    if [[ "${ALERT_EMAIL}" != *@p5.local ]]; then
      info "Une adresse réelle ne reçoit rien si les courriels partent vers Mailpit : il faut un vrai serveur SMTP."
    fi
    ask ALERT_SMTP_REAL "Livrer les courriels par un vrai serveur SMTP ? (oui = vrai serveur, non = Mailpit)" \
      "${ALERT_SMTP_REAL}" "${RE_YESNO}" "Réponds par oui ou non."
    if [[ "${ALERT_SMTP_REAL}" == "oui" ]]; then
      ask SMTP_HOST "Serveur SMTP, au format serveur:port (ex. smtp.gmail.com:587)" "${SMTP_HOST}" \
        "${RE_SMTP_HOST}" "Format attendu : serveur:port."
      ask SMTP_USER "Utilisateur SMTP (vide = pas d'authentification ; '-' = effacer une valeur mémorisée)" "${SMTP_USER}" "${RE_SMTP_USER}" \
        "Utilise lettres, chiffres, point, tiret, underscore ou @ (pas d'espace)."
      [[ "${SMTP_USER}" == "-" ]] && SMTP_USER=""
      # Lors du premier passage vers un vrai SMTP, proposer une adresse d'expédition
      # plausible (compte SMTP s'il ressemble à une adresse, sinon destinataire), plutôt que p5.local.
      if [[ "${PREVIOUS_ALERT_SMTP_REAL}" != "oui" ]]; then
        if [[ "${SMTP_USER}" =~ ${RE_EMAIL} ]]; then SMTP_FROM="${SMTP_USER}"; else SMTP_FROM="${ALERT_EMAIL}"; fi
      fi
      ask SMTP_FROM "Adresse d'expéditeur (souvent identique au compte SMTP)" "${SMTP_FROM}" \
        "${RE_EMAIL}" "Adresse de la forme nom@domaine."
      ask SMTP_TLS "Chiffrement (MandatoryStartTLS, OpportunisticStartTLS ou NoStartTLS)" "${SMTP_TLS}" \
        "${RE_TLS}" "Valeurs possibles : MandatoryStartTLS, OpportunisticStartTLS, NoStartTLS."
      if [[ "${ASSUME_DEFAULTS}" != "1" ]]; then
        read -r -s -p "  Mot de passe SMTP (saisie masquée ; Entrée = conserver l'existant) : " SMTP_PASSWORD_INPUT || true
        echo
      fi
    fi
  fi

  # Valeurs par défaut des réglages avancés (utilisées si on ne les modifie pas).
  : "${K8S_MODE:=auto}" "${K8S_KUBECONFIG_SOURCE:=}" "${APP_IMAGE_REGISTRY:=}" "${APP_IMAGE_PULL_SECRET:=}"
  : "${IMAGE_TAG:=0.1}" "${K3S_VERSION:=}" "${CPU_REQUEST:=250m}" "${CPU_LIMIT:=1}"
  : "${MEM_REQUEST:=256Mi}" "${MEM_LIMIT:=512Mi}" "${HPA_MIN:=1}" "${HPA_MAX:=5}"
  : "${HPA_CPU_TARGET:=50}" "${PROM_RETENTION:=2d}" "${GRAFANA_PORT:=3000}" "${PROM_PORT:=9090}"
  : "${MAILPIT_NODE_PORT:=30825}" "${SMTP_FROM:=grafana@p5.local}" "${MAILPIT_MEM_LIMIT:=128Mi}"
  : "${PROM_CPU_REQUEST:=200m}" "${PROM_MEM_REQUEST:=512Mi}" "${PROM_MEM_LIMIT:=1Gi}"
  : "${APP_SCRAPE_INTERVAL:=15s}" "${ALERTMANAGER_ENABLED:=non}" "${PERSISTENCE_ENABLED:=non}"
  : "${PROM_STORAGE_SIZE:=5Gi}" "${GRAFANA_STORAGE_SIZE:=1Gi}"
  : "${SMTP_HOST:=}" "${SMTP_USER:=}" "${SMTP_TLS:=MandatoryStartTLS}" "${PROM_DATASOURCE_UID:=prometheus}"

  local advanced="n"
  if [[ "${ASSUME_DEFAULTS}" != "1" ]]; then
    echo
    read -r -p "  Modifier les réglages avancés (version k3s, ressources, HPA, ports) ? [o/N] : " advanced || advanced="n"
  fi
  if [[ "${advanced}" =~ ^[oOyY]$ ]]; then
    echo; info "-- Réglages avancés --"
    if [[ "${K8S_MODE}" != "existing" ]]; then
      ask K3S_VERSION "Version de k3s (vide = dernière ; ex. v1.30.5+k3s1)" "${K3S_VERSION}" "${RE_K3S}"
    else
      info "Version k3s ignorée : le cluster existant est réutilisé."
    fi
    ask IMAGE_TAG       "Tag de l'image Docker" "${IMAGE_TAG}" "${RE_TAG}"
    ask CPU_REQUEST     "CPU demandé (request)" "${CPU_REQUEST}" "${RE_CPU}"
    ask CPU_LIMIT       "CPU maximum (limit)" "${CPU_LIMIT}" "${RE_CPU}"
    ask MEM_REQUEST     "Mémoire demandée (request)" "${MEM_REQUEST}" "${RE_MEM}"
    ask MEM_LIMIT       "Mémoire maximum (limit)" "${MEM_LIMIT}" "${RE_MEM}"
    ask HPA_MIN         "HPA : réplicas minimum" "${HPA_MIN}" "${RE_INT}"
    ask HPA_MAX         "HPA : réplicas maximum" "${HPA_MAX}" "${RE_INT}"
    ask HPA_CPU_TARGET  "HPA : cible CPU (% de la request)" "${HPA_CPU_TARGET}" "${RE_INT}"
    ask PROM_RETENTION  "Rétention Prometheus (ex. 2d, 12h)" "${PROM_RETENTION}" "${RE_RETENTION}"
    ask GRAFANA_PORT    "Port Grafana sur la VM" "${GRAFANA_PORT}" "${RE_PORT}"
    ask PROM_PORT       "Port Prometheus sur la VM" "${PROM_PORT}" "${RE_PORT}"
    ask MAILPIT_NODE_PORT "Port de l'interface Mailpit (NodePort)" "${MAILPIT_NODE_PORT}" "${RE_NODEPORT}" \
      "Un NodePort doit être compris entre 30000 et 32767."
    ask SMTP_FROM       "Adresse d'expéditeur des courriels Grafana" "${SMTP_FROM}" "${RE_EMAIL}" \
      "Adresse de la forme nom@domaine."

    echo; info "-- Monitoring : ressources, collecte, stockage --"
    ask PROM_CPU_REQUEST  "Prometheus : CPU demandé (request)" "${PROM_CPU_REQUEST}" "${RE_CPU}"
    ask PROM_MEM_REQUEST  "Prometheus : mémoire demandée (request)" "${PROM_MEM_REQUEST}" "${RE_MEM}"
    ask PROM_MEM_LIMIT    "Prometheus : mémoire maximum (limit ; dépassée = pod tué)" "${PROM_MEM_LIMIT}" "${RE_MEM}"
    ask MAILPIT_MEM_LIMIT "Mailpit : mémoire maximum (limit)" "${MAILPIT_MEM_LIMIT}" "${RE_MEM}"
    ask APP_SCRAPE_INTERVAL "Intervalle de collecte des métriques de l'appli (ex. 15s)" "${APP_SCRAPE_INTERVAL}" "${RE_INTERVAL}" \
      "Durée de la forme 15s ou 1m."
    ask ALERTMANAGER_ENABLED "Activer Alertmanager (alertes Prometheus, en plus de celles de Grafana) ? (oui/non)" "${ALERTMANAGER_ENABLED}" "${RE_YESNO}" \
      "Réponds par oui ou non."
    ask PERSISTENCE_ENABLED "Stockage persistant pour Prometheus et Grafana (survit aux redémarrages) ? (oui/non)" "${PERSISTENCE_ENABLED}" "${RE_YESNO}" \
      "Réponds par oui ou non."
    if [[ "${PERSISTENCE_ENABLED}" == "oui" ]]; then
      ask PROM_STORAGE_SIZE    "Prometheus : taille du volume" "${PROM_STORAGE_SIZE}" "${RE_MEM}"
      ask GRAFANA_STORAGE_SIZE "Grafana : taille du volume" "${GRAFANA_STORAGE_SIZE}" "${RE_MEM}"
    fi
    ask PROM_DATASOURCE_UID "uid de la source Prometheus dans Grafana (voir Connections > Data sources)" \
      "${PROM_DATASOURCE_UID}" "${RE_UID}" "Lettres, chiffres, - et _ uniquement."
  fi
}

# --- 2. Enregistrement de la configuration -----------------------------------
write_config() {
  {
    echo "# Généré par install.sh : ne contient aucun secret."
    local v
    for v in "${CONFIG_VARS[@]}"; do
      printf '%s=%q\n' "${v}" "${!v}"   # %q protège espaces et caractères spéciaux
    done
  } > "${ROOT_DIR}/config.env"
  chmod 600 "${ROOT_DIR}/config.env"
}

show_summary() {
  step "Récapitulatif"
  local v
  for v in "${CONFIG_VARS[@]}"; do
    printf '    %-22s %s\n' "${v}" "${!v:-<vide>}"
  done
  echo "    Étapes à exécuter      : ${STEPS}"
  if [[ "${ASSUME_DEFAULTS}" != "1" ]]; then
    local go
    read -r -p $'\n  Lancer l\'installation ? [O/n] : ' go || go="n"
    [[ "${go:-O}" =~ ^[oOyY]?$ ]] || die "Abandon à ta demande (config.env conservé)."
  fi
}

# --- 3. SSH ------------------------------------------------------------------
# build_ssh_opts est définie dans lib/common.sh (partagée avec bench.sh).
# check_ssh <user@ip> <k8s|load> : SSH par la clé du rôle et sudo sans mot de passe.
check_ssh() {
  local target="$1" role="$2"
  build_ssh_opts "${role}"
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${target}" true 2>/dev/null \
    || die "Connexion SSH impossible vers ${target}. Teste : ssh -i <clé> ${target}"
  ssh "${SSH_OPTS[@]}" "${target}" 'sudo -n true' 2>/dev/null \
    || die "${target} : sudo demande un mot de passe (les scripts en ont besoin sans)."
  ok "SSH et sudo fonctionnent sur ${target}"
}

# push_files <user@ip> : copie ce dossier dans ~/p5-lab sur la VM (tar via SSH,
# sans dépendre de rsync).
push_files() {
  local target="$1" role="$2"
  build_ssh_opts "${role}"
  tar -C "${ROOT_DIR}" --exclude='.git' -cf - . \
    | ssh "${SSH_OPTS[@]}" "${target}" 'mkdir -p ~/p5-lab && tar -C ~/p5-lab -xf -'
  ok "Fichiers copiés sur ${target}:~/p5-lab"
}

# run_remote <user@ip> <script> : exécute un script d'étape sur la VM.
run_remote() {
  local target="$1" script="$2" role="$3"
  build_ssh_opts "${role}"
  step ">>> ${script} sur ${target}"
  ssh "${SSH_OPTS[@]}" "${target}" "cd ~/p5-lab && bash scripts/${script}" \
    || die "L'étape ${script} a échoué sur ${target} (voir les messages ci-dessus)."
}

# --- Déroulement -------------------------------------------------------------
# --- Mode nettoyage : désinstalle tout puis s'arrête -------------------------
if [[ "${CLEAN}" == "1" ]]; then
  # Si une configuration existe déjà, on la réutilise sans reposer les questions.
  [[ -f "${ROOT_DIR}/config.env" ]] && ASSUME_DEFAULTS=1
  collect_config
  K8S_TARGET="$(ssh_target_for_role k8s "${K8S_IP}")"
  LOAD_TARGET="$(ssh_target_for_role load "${LOAD_IP}")"

  warn "Le nettoyage retire les composants P5 sur ${K8S_TARGET} et ${LOAD_TARGET}. En mode cluster existant, Kubernetes, kubelet, containerd, Helm et Docker partagés sont conservés."
  read -r -p "  Confirmer le nettoyage des deux machines ? [o/N] : " go || go="n"
  [[ "${go}" =~ ^[oOyY]$ ]] || die "Abandon à ta demande."

  for role in k8s load; do
    if [[ "${role}" == "k8s" ]]; then t="${K8S_TARGET}"; else t="${LOAD_TARGET}"; fi
    check_ssh "${t}" "${role}"
    push_files "${t}" "${role}"
    build_ssh_opts "${role}"
    step ">>> 99_cleanup.sh sur ${t}"
    ssh "${SSH_OPTS[@]}" "${t}" "cd ~/p5-lab && bash scripts/99_cleanup.sh -y ${role}" \
      || warn "Le nettoyage de ${t} a signalé un problème."
  done
  step "Machines nettoyées. Relance ./install.sh pour tester l'installation."
  exit 0
fi

collect_config
# En mode existing, l'image doit être publiée dans un registre accessible à
# tous les workers. Détecter l'absence du registre avant toute connexion ou
# modification distante, plutôt que d'échouer après l'installation de la base.
if should_run app && [[ "${K8S_MODE}" == "existing" && -z "${APP_IMAGE_REGISTRY}" ]]; then
  die "K8S_MODE=existing nécessite APP_IMAGE_REGISTRY pour déployer l'application sur un cluster multi-nœuds.
    Renseigne APP_IMAGE_REGISTRY dans config.env (registre TLS joignable par tous les nœuds), puis relance.
    Pour installer temporairement uniquement la base, le monitoring et lab-load : ./install.sh --only base,monitoring,load.
    Le dashboard MLOps restera sans métriques tant que l'application n'est pas déployée et collectée."
fi
write_config
show_summary
write_config   # réécrit au cas où le récapitulatif a été validé tel quel

K8S_TARGET="$(ssh_target_for_role k8s "${K8S_IP}")"
LOAD_TARGET="$(ssh_target_for_role load "${LOAD_IP}")"

step "Vérification des connexions"
check_ssh "${K8S_TARGET}" k8s
check_ssh "${LOAD_TARGET}" load

step "Envoi des scripts sur les VM"
push_files "${K8S_TARGET}" k8s
push_files "${LOAD_TARGET}" load

should_run base       && run_remote "${K8S_TARGET}"  "10_base_k8s.sh" k8s
should_run app        && run_remote "${K8S_TARGET}"  "20_deploy_app.sh" k8s
# Mot de passe SMTP : transmis par le flux SSH (jamais en argument de commande ni dans
# config.env) vers un fichier temporaire en droits 600, que le script 30 range dans un
# Secret Kubernetes puis supprime.
if should_run monitoring && [[ "${ALERT_SMTP_REAL}" == "oui" && -n "${SMTP_PASSWORD_INPUT:-}" ]]; then
  printf '%s' "${SMTP_PASSWORD_INPUT}" \
    | { build_ssh_opts k8s; ssh "${SSH_OPTS[@]}" "${K8S_TARGET}" 'umask 077; cat > "$HOME/.p5-smtp-pass"'; }
fi
SMTP_PASSWORD_INPUT=""
should_run monitoring && run_remote "${K8S_TARGET}"  "30_monitoring.sh" k8s
should_run load       && run_remote "${LOAD_TARGET}" "40_load_generator.sh" load
should_run verify     && run_remote "${K8S_TARGET}"  "50_verify.sh" k8s

# --- Fin ---------------------------------------------------------------------
step "Installation terminée"

# Ligne d'information sur Mailpit, affichée seulement s'il est installé.
MAILPIT_LINE=""
if [[ "${MAILPIT_ENABLED}" == "oui" ]]; then
  MAILPIT_LINE="  Mailpit     : http://${K8S_IP}:${MAILPIT_NODE_PORT}   (courriels de test)"
fi

cat <<EOF

  Grafana     : http://${K8S_IP}:${GRAFANA_PORT}   (identifiant : admin)
  Prometheus  : http://${K8S_IP}:${PROM_PORT}/targets
${MAILPIT_LINE}

  Mot de passe Grafana (à lancer sur lab-k8s) :
    kubectl -n ${MONITORING_NAMESPACE} get secret grafana-admin \\
      -o jsonpath='{.data.admin-password}' | base64 -d; echo

  Lancer un benchmark (sur lab-load) :
    ~/p5/bench/run_scenario.sh b1

  Observer en direct (sur lab-k8s) :
    watch -n 2 'kubectl -n ${APP_NAMESPACE} top pods; echo; kubectl -n ${APP_NAMESPACE} get hpa'

EOF

#!/usr/bin/env bash
# =============================================================================
# scripts/10_base_k8s.sh : préparation de lab-k8s            [S'EXÉCUTE SUR LAB-K8S]
#
# Deux modes sûrs :
#   - K8S_MODE=k3s      : crée/utilise le cluster k3s dédié au laboratoire ;
#   - K8S_MODE=existing : réutilise le cluster déjà administré par l'équipe
#                         (kubeadm, RKE2 ou cluster existant via kubeconfig).
#   - K8S_MODE=auto     : détecte un cluster existant ; n'installe k3s qu'en
#                         l'absence de toute distribution Kubernetes détectée.
#
# En mode existing, ce script ne met PAS à niveau le système et ne touche PAS
# au kubelet, containerd, CNI, etcd ni aux manifests du control-plane.
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
load_config

K8S_MODE="${K8S_MODE:-auto}"
K8S_KUBECONFIG_SOURCE="${K8S_KUBECONFIG_SOURCE:-}"

apt_get() {
  sudo env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get -y -o Dpkg::Options::=--force-confold "$@"
}

write_cluster_mode() {
  local mode="$1"
  mkdir -p "${HOME}/p5/k8s"
  printf 'K8S_EFFECTIVE_MODE=%q\n' "${mode}" > "${HOME}/p5/k8s/cluster-mode.env"
  chmod 600 "${HOME}/p5/k8s/cluster-mode.env"
}

ensure_user_kubeconfig() {
  local source_path="" target="${HOME}/.kube/config"
  mkdir -p "${HOME}/.kube"
  chmod 700 "${HOME}/.kube"

  # Préserver un kubeconfig utilisateur déjà fonctionnel.
  if [[ -s "${target}" ]] && KUBECONFIG="${target}" kubectl get nodes --request-timeout=8s >/dev/null 2>&1; then
    ok "Kubeconfig utilisateur existant et fonctionnel conservé."
  else
    if [[ -n "${K8S_KUBECONFIG_SOURCE}" ]]; then
      source_path="$(expand_ssh_key_path "${K8S_KUBECONFIG_SOURCE}")"
      if [[ ! -s "${source_path}" ]] && ! sudo -n test -s "${source_path}" 2>/dev/null; then
        die "K8S_KUBECONFIG_SOURCE est introuvable ou vide : ${source_path}. Vérifie config.env."
      fi
    elif sudo -n test -s /etc/kubernetes/admin.conf 2>/dev/null; then
      source_path="/etc/kubernetes/admin.conf"
    elif sudo -n test -s /etc/rancher/rke2/rke2.yaml 2>/dev/null; then
      source_path="/etc/rancher/rke2/rke2.yaml"
    elif sudo -n test -s /etc/rancher/k3s/k3s.yaml 2>/dev/null; then
      source_path="/etc/rancher/k3s/k3s.yaml"
    else
      die "Aucun kubeconfig existant trouvé.
    Place un fichier fonctionnel dans ~/.kube/config, ou renseigne K8S_KUBECONFIG_SOURCE dans config.env.
    Pour kubeadm, le fichier habituel est /etc/kubernetes/admin.conf."
    fi

    info "Installation du kubeconfig depuis ${source_path} vers ${target}."
    sudo install -o "$(id -un)" -g "$(id -gn)" -m 0600 "${source_path}" "${target}"
  fi

  export KUBECONFIG="${target}"
  if ! kubectl get nodes --request-timeout=15s; then
    die "Le kubeconfig ${target} ne permet pas de joindre l'API Kubernetes.
    Vérifie le champ server: dans ce fichier, le certificat et l'adresse du control-plane."
  fi
  ok "Kubeconfig prêt : ${target}"
  LINE='export KUBECONFIG=$HOME/.kube/config'
  grep -qxF "${LINE}" "${HOME}/.bashrc" 2>/dev/null || echo "${LINE}" >> "${HOME}/.bashrc"
}

install_helm() {
  step "Installation de Helm"
  if command -v helm >/dev/null 2>&1; then
    ok "Helm déjà installé : $(helm version --short)"
  else
    curl -fsSL --retry 3 https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | sudo bash
    ok "Helm installé : $(helm version --short)"
  fi
}

# --- Détection avant toute modification du système --------------------------
step "Détection du cluster Kubernetes"
K8S_EFFECTIVE_MODE="$(resolve_k8s_mode)"
write_cluster_mode "${K8S_EFFECTIVE_MODE}"
ok "Mode Kubernetes retenu : ${K8S_EFFECTIVE_MODE} (configuration demandée : ${K8S_MODE})."

# --- 1. Système et horloge ---------------------------------------------------
step "Préparation système (mode ${K8S_EFFECTIVE_MODE})"
if [[ "${K8S_EFFECTIVE_MODE}" == "existing" ]]; then
  # Pas de dist-upgrade sur un nœud qui héberge le control-plane d'autres pôles.
  apt_get update
  apt_get install curl ca-certificates openssl
  ok "Mise à jour des index et dépendances de base uniquement ; aucun upgrade système."
else
  apt_get update
  apt_get upgrade
  apt_get install curl ca-certificates openssl
fi
if [[ "${K8S_EFFECTIVE_MODE}" == "k3s" ]]; then
  sudo timedatectl set-ntp true || warn "Impossible d'activer le NTP (non bloquant)."
else
  info "Synchronisation horaire laissée à la configuration de l'équipe qui administre le cluster existant."
fi

# --- 2. Cluster Kubernetes --------------------------------------------------
if [[ "${K8S_EFFECTIVE_MODE}" == "k3s" ]]; then
  step "Installation / vérification de k3s"
  if is_kubeadm_node || is_rke2_node; then
    die "Un nœud kubeadm/RKE2 vient d'être détecté. Refus d'installer k3s sur cette machine."
  fi
  if is_k3s_service_active; then
    ok "Service k3s déjà actif."
  elif command -v k3s >/dev/null 2>&1 && systemctl list-unit-files k3s.service --no-legend 2>/dev/null | grep -q k3s; then
    sudo systemctl enable --now k3s
  else
    K3S_ENV=()
    [[ -n "${K3S_VERSION:-}" ]] && K3S_ENV+=("INSTALL_K3S_VERSION=${K3S_VERSION}")
    curl -sfL https://get.k3s.io | sudo env "${K3S_ENV[@]}" sh -
  fi

  wait_until "service k3s actif" 120 systemctl is-active --quiet k3s \
    || die "Le service k3s n'est pas actif (voir : sudo journalctl -u k3s -n 100 --no-pager)."
  wait_until "API k3s disponible" 180 sudo k3s kubectl get nodes \
    || die "L'API k3s ne répond pas après 3 minutes (voir : sudo journalctl -u k3s)."

  mkdir -p "${HOME}/.kube"
  sudo install -o "$(id -un)" -g "$(id -gn)" -m 0600 /etc/rancher/k3s/k3s.yaml "${HOME}/.kube/config"
  export KUBECONFIG="${HOME}/.kube/config"
  LINE='export KUBECONFIG=$HOME/.kube/config'
  grep -qxF "${LINE}" "${HOME}/.bashrc" 2>/dev/null || echo "${LINE}" >> "${HOME}/.bashrc"
  kubectl wait --for=condition=Ready node --all --timeout=180s \
    || die "Un ou plusieurs nœuds k3s ne sont pas Ready."
  ok "Cluster k3s opérationnel."
else
  step "Réutilisation du cluster Kubernetes existant"
  if is_k3s_service_active && (is_kubeadm_node || is_rke2_node); then
    die "k3s est encore actif en parallèle du cluster existant. Arrête-le d'abord avec 'sudo systemctl disable --now k3s', puis vérifie l'API kubeadm/RKE2."
  fi
  command -v kubectl >/dev/null 2>&1 \
    || die "kubectl est absent. Installe la version compatible avec le cluster existant avant de continuer."
  ensure_user_kubeconfig
  ok "Aucun paquet Kubernetes, kubelet ou runtime containerd n'a été installé ou mis à niveau."
fi

# --- 3. Helm -----------------------------------------------------------------
install_helm

# --- 4. Outil de construction d'image ---------------------------------------
step "Préparation du constructeur d'image"
if [[ "${K8S_EFFECTIVE_MODE}" == "k3s" ]]; then
  # Mode autonome : Docker est utilisé pour construire puis importer dans k3s.
  if ! command -v docker >/dev/null 2>&1; then
    apt_get install docker.io
  fi
  sudo systemctl enable --now docker
  sudo usermod -aG docker "$(id -un)" || true
  ok "Docker prêt pour la construction locale de l'image k3s."
else
  # Sur un cluster partagé, ne pas installer Docker/containerd : utiliser Podman
  # (rootless) comme constructeur, ou conserver un Docker déjà présent.
  if ! command -v docker >/dev/null 2>&1 && ! command -v podman >/dev/null 2>&1; then
    apt_get install podman
  fi
  if command -v podman >/dev/null 2>&1; then
    ok "Podman disponible pour construire/pousser l'image vers le registre partagé."
  elif command -v docker >/dev/null 2>&1; then
    ok "Docker déjà présent ; aucun service runtime n'a été modifié."
  else
    die "Aucun constructeur d'image disponible (docker ou podman)."
  fi
fi

# --- 5. Validation des capacités Kubernetes ---------------------------------
step "Validation du cluster"
kubectl get nodes -o wide
if [[ "${K8S_EFFECTIVE_MODE}" == "existing" ]]; then
  if kubectl top nodes >/dev/null 2>&1; then
    kubectl top nodes
    ok "metrics-server fonctionne sur le cluster existant."
  else
    warn "kubectl top nodes ne fonctionne pas : metrics-server est absent ou non prêt. Le script ne l'installe pas automatiquement sur un cluster partagé ; demande au pôle qui administre le cluster de l'activer."
  fi
else
  if wait_until "metrics-server prêt" 240 kubectl top nodes; then
    kubectl top nodes
    ok "OBS-1 : kubectl top fonctionne."
  else
    warn "metrics-server ne répond pas encore. Réessaie kubectl top nodes dans 1-2 min."
  fi
fi

step "Étape 10 terminée"
info "Mode effectif : ${K8S_EFFECTIVE_MODE}"
info "Fichier de mode : ${HOME}/p5/k8s/cluster-mode.env"

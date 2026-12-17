#!/usr/bin/env bash
# =============================================================================
# scripts/99_cleanup.sh : nettoyage contrôlé du laboratoire P5
#
# Usage : bash scripts/99_cleanup.sh [-y] [k8s|load]
#
# ROLE=k8s, mode k3s : désinstalle le cluster k3s dédié, Helm et Docker installés
#                      par le mode autonome ; retire les fichiers P5.
# ROLE=k8s, mode existing : retire UNIQUEMENT les ressources P5 (release Helm,
#                           application, ServiceMonitor, Mailpit, port-forwards).
#                           Ne désinstalle jamais Kubernetes, kubelet, containerd,
#                           Helm, Docker ni le kubeconfig partagé.
# ROLE=load : retire k6 et les fichiers P5 de la machine de charge.
# =============================================================================
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
if [[ -f "${ROOT_DIR}/config.env" ]]; then
  # shellcheck disable=SC1091
  source "${ROOT_DIR}/config.env"
fi

ASSUME_DEFAULTS=0
ROLE="k8s"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y) ASSUME_DEFAULTS=1; shift ;;
    k8s|load) ROLE="$1"; shift ;;
    *) warn "Argument ignoré : $1"; shift ;;
  esac
done

K8S_MODE="${K8S_MODE:-auto}"
MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
APP_NAMESPACE="${APP_NAMESPACE:-p5-lab}"
APP_NAME="${APP_NAME:-p5-app}"

if [[ "${ASSUME_DEFAULTS}" != "1" ]]; then
  warn "Le nettoyage retire les composants P5 sur $(hostname)."
  if [[ "${ROLE}" == "k8s" ]]; then
    warn "En mode cluster existant, le cluster Kubernetes et ses composants système seront conservés."
  fi
  read -r -p "  Continuer ? [o/N] : " answer || answer="n"
  [[ "${answer}" =~ ^[oOyY]$ ]] || die "Abandon."
fi

# --- Port-forwards P5 --------------------------------------------------------
# Ces unités n'existent que sur lab-k8s. Ne pas arrêter les port-forward
# d'autres équipes (ni lancer pkill sur tous les processus kubectl).
if [[ "${ROLE}" == "k8s" ]]; then
  step "Arrêt des port-forward P5"
  for unit in p5-pf-grafana p5-pf-prometheus; do
    sudo systemctl disable --now "${unit}" >/dev/null 2>&1 || true
    sudo rm -f "/etc/systemd/system/${unit}.service"
  done
  sudo systemctl daemon-reload >/dev/null 2>&1 || true
fi

if [[ "${ROLE}" == "load" ]]; then
  # --- lab-load : retirer uniquement k6 et les fichiers de bench P5 ----------
  step "Désinstallation de k6 sur le générateur de charge"
  if command -v dpkg >/dev/null 2>&1 && dpkg -s k6 >/dev/null 2>&1; then
    sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y k6 >/dev/null 2>&1 \
      && ok "k6 désinstallé." || warn "La désinstallation de k6 a échoué."
  else
    info "k6 n'est pas installé."
  fi
  sudo rm -f /etc/apt/sources.list.d/k6.list /usr/share/keyrings/k6-archive-keyring.gpg
else
  # --- lab-k8s : détecter le mode effectif avec priorité à la sécurité -------
  EFFECTIVE_MODE=""
  if is_kubeadm_node || is_rke2_node; then
    EFFECTIVE_MODE="existing"
    if is_k3s_service_active; then
      warn "k3s est actif en parallèle du control-plane existant : arrêt/désactivation de k3s uniquement. Aucun script k3s-uninstall ne sera exécuté."
      sudo systemctl disable --now k3s >/dev/null 2>&1 \
        || warn "Impossible d'arrêter k3s automatiquement ; arrête-le manuellement pour libérer le port 6443."
    fi
  elif [[ "${K8S_MODE}" == "existing" ]]; then
    EFFECTIVE_MODE="existing"
  elif [[ -s "${HOME}/p5/k8s/cluster-mode.env" ]]; then
    # shellcheck disable=SC1090
    source "${HOME}/p5/k8s/cluster-mode.env"
    EFFECTIVE_MODE="${K8S_EFFECTIVE_MODE:-existing}"
  elif is_k3s_service_active || [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
    EFFECTIVE_MODE="k3s"
  else
    EFFECTIVE_MODE="${K8S_MODE}"
    [[ "${EFFECTIVE_MODE}" == "auto" ]] && EFFECTIVE_MODE="existing"
  fi

  if [[ "${EFFECTIVE_MODE}" == "existing" ]]; then
    # IMPORTANT : ne pas lancer k3s-uninstall.sh sur kubeadm/RKE2. Ce script
    # peut supprimer des règles iptables et interfaces CNI communes au cluster.
    step "Retrait des seules ressources P5 du cluster existant"
    if command -v kubectl >/dev/null 2>&1 && kubectl get nodes --request-timeout=8s >/dev/null 2>&1; then
      MONITORING_NS_OWNER="$(kubectl -n "${MONITORING_NAMESPACE}" get configmap p5-project-ownership \
        -o jsonpath='{.data.owner}' 2>/dev/null || true)"
      if [[ "${MONITORING_NS_OWNER}" == "p5-lab" ]] && command -v helm >/dev/null 2>&1; then
        RELEASE_TO_REMOVE="p5-kps"
        helm -n "${MONITORING_NAMESPACE}" uninstall "${RELEASE_TO_REMOVE}" >/dev/null 2>&1 \
          && ok "Release Helm ${RELEASE_TO_REMOVE} désinstallée." || info "Release Helm ${RELEASE_TO_REMOVE} absente."
      else
        warn "Namespace ${MONITORING_NAMESPACE} non marqué P5 : aucune release Helm n'est désinstallée."
      fi
      APP_NS_OWNER="$(kubectl -n "${APP_NAMESPACE}" get configmap p5-project-ownership \
        -o jsonpath='{.data.owner}' 2>/dev/null || true)"
      if [[ "${APP_NS_OWNER}" == "p5-lab" ]]; then
        kubectl -n "${APP_NAMESPACE}" delete deployment "${APP_NAME}" service "${APP_NAME}" hpa "${APP_NAME}" servicemonitor "${APP_NAME}" \
          --ignore-not-found >/dev/null 2>&1 \
          && ok "Ressources de l'application P5 retirées (marqueur d'appartenance conservé)." \
          || warn "Certaines ressources de l'application P5 n'ont pas pu être supprimées."
      else
        warn "Namespace ${APP_NAMESPACE} non marqué comme P5 : aucune ressource applicative n'est supprimée pour protéger les autres pôles."
      fi

      if [[ "${MONITORING_NS_OWNER}" == "p5-lab" ]]; then
        kubectl -n "${MONITORING_NAMESPACE}" delete deployment mailpit service mailpit service mailpit-ui \
          secret grafana-admin secret grafana-smtp configmap p5-dashboard-plateforme \
          configmap p5-dashboard-kubernetes-resources configmap p5-dashboard-mlops-inference \
          configmap p5-dashboard-benchmark-monitoring configmap p5-dashboard-kubernetes-overview \
          configmap p5-alerting-state --ignore-not-found >/dev/null 2>&1 || true
        ok "Ressources de monitoring P5 retirées."
      else
        warn "Namespace ${MONITORING_NAMESPACE} non marqué comme P5 : ses objets sont conservés."
      fi
      ok "Nettoyage P5 terminé. Les namespaces et leurs marqueurs d'appartenance P5 sont conservés, ainsi que le cluster partagé."
    else
      warn "API Kubernetes inaccessible : les ressources P5 ne peuvent pas être supprimées. Le cluster et les fichiers kubeconfig sont conservés."
    fi
    info "Mode cluster existant : kubelet, containerd, CNI, etcd, Helm, Docker/Podman et ~/.kube/config sont conservés."
  else
    step "Désinstallation du cluster k3s dédié"
    if [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
      sudo /usr/local/bin/k3s-uninstall.sh >/dev/null 2>&1 \
        && ok "k3s désinstallé." || warn "La désinstallation k3s a signalé un problème."
    else
      info "k3s n'est pas installé."
    fi

    step "Suppression de Helm (mode k3s dédié uniquement)"
    sudo rm -f /usr/local/bin/helm
    rm -rf "${HOME}/.cache/helm" "${HOME}/.config/helm" "${HOME}/.local/share/helm"

    step "Désinstallation de Docker (mode k3s dédié uniquement)"
    if command -v dpkg >/dev/null 2>&1 && dpkg -s docker.io >/dev/null 2>&1; then
      sudo systemctl stop docker docker.socket >/dev/null 2>&1 || true
      sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y docker.io >/dev/null 2>&1 || true
      sudo env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >/dev/null 2>&1 || true
      sudo rm -rf /var/lib/docker
      ok "Docker.io désinstallé."
    else
      info "docker.io n'est pas installé par le projet."
    fi
    rm -rf "${HOME}/.kube"
  fi
fi

# --- Fichiers P5 -------------------------------------------------------------
step "Suppression des fichiers de travail P5"
rm -rf "${HOME}/p5" "${HOME}/.p5-smtp-pass" \
  "${HOME}"/pf-grafana.log "${HOME}"/pf-prometheus.log
if [[ "${ROLE}" == "k8s" && "${EFFECTIVE_MODE:-existing}" == "k3s" && -f "${HOME}/.bashrc" ]]; then
  grep -vxF 'export KUBECONFIG=$HOME/.kube/config' "${HOME}/.bashrc" > "${HOME}/.bashrc.tmp" || true
  mv "${HOME}/.bashrc.tmp" "${HOME}/.bashrc"
fi
ok "Fichiers P5 supprimés."
step "Nettoyage terminé sur $(hostname) (rôle ${ROLE})."

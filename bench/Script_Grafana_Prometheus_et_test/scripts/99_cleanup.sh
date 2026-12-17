#!/usr/bin/env bash
# =============================================================================
# scripts/99_cleanup.sh : remet une VM du lab dans son état « avant »
#                                      [S'EXÉCUTE SUR LAB-K8S ET/OU LAB-LOAD]
#
# Désinstalle tout ce que install.sh a ajouté, sur la machine où il est lancé :
#   - port-forward Grafana/Prometheus en arrière-plan ;
#   - k3s (cluster, pods, volumes, images importées) ;
#   - Helm, Docker (et ses images), k6 ;
#   - dossiers de travail ~/p5, ~/.kube et journaux ~/pf-*.log.
#
# Il est sans danger sur une machine où certains éléments n'existent pas :
# chaque suppression est ignorée si l'élément est absent.
#
# NE TOUCHE PAS : le système Ubuntu, les mises à jour apt déjà appliquées, ta
# clé SSH, ni le dossier ~/p5-lab (celui qui contient ce script).
#
# Usage : bash scripts/99_cleanup.sh        # demande confirmation
#         bash scripts/99_cleanup.sh -y     # sans confirmation
# =============================================================================
set -uo pipefail   # pas de « -e » : un élément absent ne doit pas tout arrêter

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"

# --- Confirmation ------------------------------------------------------------
if [[ "${1:-}" != "-y" ]]; then
  warn "Cela supprime k3s, Docker, Helm, k6 et le dossier ~/p5 sur $(hostname)."
  read -r -p "  Continuer ? [o/N] : " answer || answer="n"
  [[ "${answer}" =~ ^[oOyY]$ ]] || die "Abandon."
fi

# --- 1. Processus en arrière-plan -------------------------------------------
step "Arrêt des port-forward"
# Services systemd créés par 30_monitoring.sh
for unit in p5-pf-grafana p5-pf-prometheus; do
  sudo systemctl disable --now "${unit}" >/dev/null 2>&1
  sudo rm -f "/etc/systemd/system/${unit}.service"
done
sudo systemctl daemon-reload
pkill -f "kubectl.*port-forward" && ok "Port-forward arrêtés." || info "Aucun port-forward actif."

# --- 2. k3s ------------------------------------------------------------------
step "Désinstallation de k3s"
if [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
  # Script fourni par k3s : supprime le service, les conteneurs, /var/lib/rancher...
  sudo /usr/local/bin/k3s-uninstall.sh >/dev/null 2>&1
  ok "k3s désinstallé."
else
  info "k3s n'est pas installé."
fi

# --- 3. Helm -----------------------------------------------------------------
step "Suppression de Helm"
sudo rm -f /usr/local/bin/helm
rm -rf "${HOME}/.cache/helm" "${HOME}/.config/helm" "${HOME}/.local/share/helm"
ok "Helm supprimé."

# --- 4. Docker ---------------------------------------------------------------
step "Désinstallation de Docker"
if dpkg -s docker.io >/dev/null 2>&1; then
  sudo systemctl stop docker docker.socket >/dev/null 2>&1
  sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y docker.io >/dev/null 2>&1
  sudo env DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >/dev/null 2>&1
  sudo rm -rf /var/lib/docker   # images et conteneurs
  ok "Docker désinstallé."
else
  info "Docker n'est pas installé."
fi

# --- 5. k6 -------------------------------------------------------------------
step "Désinstallation de k6"
if dpkg -s k6 >/dev/null 2>&1; then
  sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y k6 >/dev/null 2>&1
  ok "k6 désinstallé."
else
  info "k6 n'est pas installé."
fi
sudo rm -f /etc/apt/sources.list.d/k6.list /usr/share/keyrings/k6-archive-keyring.gpg

# --- 6. Fichiers de travail --------------------------------------------------
step "Suppression des fichiers de travail"
rm -rf "${HOME}/p5" "${HOME}/.kube" "${HOME}"/pf-grafana.log "${HOME}"/pf-prometheus.log "${HOME}/.p5-smtp-pass"

# Retire de ~/.bashrc la ligne ajoutée par 10_base_k8s.sh (ligne exacte seulement).
if [[ -f "${HOME}/.bashrc" ]]; then
  grep -vxF 'export KUBECONFIG=$HOME/.kube/config' "${HOME}/.bashrc" > "${HOME}/.bashrc.tmp" || true
  mv "${HOME}/.bashrc.tmp" "${HOME}/.bashrc"
fi
ok "Fichiers supprimés."

step "Nettoyage terminé sur $(hostname)"
info "Tu peux relancer ./install.sh depuis l'hôte."

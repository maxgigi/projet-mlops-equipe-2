#!/usr/bin/env bash
# =============================================================================
# 00_recover_kubeadm_k3s_collision.sh
# Récupération non destructive si k3s a été lancé par erreur sur un control-plane
# kubeadm. Arrête/désactive uniquement l'unité k3s ; ne lance JAMAIS k3s-uninstall.
# Usage : bash scripts/00_recover_kubeadm_k3s_collision.sh [--yes]
# =============================================================================
set -euo pipefail

ASSUME_YES=0
if [[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]]; then ASSUME_YES=1; fi

if [[ ! -s /etc/kubernetes/admin.conf ]] && ! sudo test -s /etc/kubernetes/admin.conf 2>/dev/null; then
  if [[ ! -f /etc/kubernetes/manifests/kube-apiserver.yaml ]] \
    && ! sudo test -f /etc/kubernetes/manifests/kube-apiserver.yaml 2>/dev/null; then
    echo "[ERREUR] Aucun marqueur de control-plane kubeadm trouvé. Aucune action effectuée." >&2
    exit 1
  fi
fi

K3S_STATE="$(systemctl show k3s --property=ActiveState --value 2>/dev/null || true)"
K3S_LISTENER=""
if command -v ss >/dev/null 2>&1; then
  K3S_LISTENER="$(sudo ss -H -ltnp 'sport = :6443' 2>/dev/null || true)"
fi
if [[ ! "${K3S_STATE}" =~ ^(active|activating|reloading)$ ]] \
  && ! systemctl is-active --quiet k3s 2>/dev/null \
  && [[ ! "${K3S_LISTENER}" =~ k3s-server|k3s ]]; then
  echo "[INFO] Aucun service/processus k3s actif ou en cours de démarrage. Aucune action nécessaire."
  exit 0
fi

echo "[ATTENTION] Un control-plane kubeadm existe sur cette machine et le service k3s est actif."
echo "            Le service k3s occupe potentiellement le port 6443 du kube-apiserver."
echo "            Cette procédure va uniquement exécuter : systemctl disable --now k3s"
echo "            Elle ne supprime ni /var/lib/rancher, ni les règles CNI/iptables, ni containerd."
echo "            Ne lance pas k3s-uninstall.sh sur ce control-plane partagé."
if (( ASSUME_YES == 0 )); then
  read -r -p "Arrêter et désactiver uniquement k3s ? [o/N] : " answer || answer="n"
  [[ "${answer}" =~ ^[oOyY]$ ]] || { echo "[INFO] Opération annulée."; exit 0; }
fi

sudo systemctl disable --now k3s

echo "[INFO] k3s est arrêté/désactivé. Attente du retour de l'API kubeadm..."
for attempt in $(seq 1 36); do
  if sudo ss -ltnp 'sport = :6443' 2>/dev/null | grep -q 'k3s-server'; then
    echo "[INFO] Le processus k3s libère encore le port 6443 ; attente..."
  elif sudo env KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes --request-timeout=5s; then
    echo "[OK] L'API du cluster kubeadm répond à nouveau."
    exit 0
  fi
  sleep 5
done

echo "[ERREUR] L'API kubeadm n'a pas répondu après 180 secondes." >&2
echo "Consulte les journaux du kubelet et du runtime :" >&2
echo "  sudo journalctl -u kubelet -n 100 --no-pager" >&2
echo "  sudo journalctl -u containerd -n 100 --no-pager" >&2
echo "Vérifie aussi : sudo ss -ltnp 'sport = :6443'" >&2
echo "Aucun script de désinstallation/ nettoyage CNI n'a été exécuté." >&2
exit 1

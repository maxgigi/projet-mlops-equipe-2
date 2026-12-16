# Pannes rencontrées et résolues

## Panne n°1 – kubeadm init échoue (control plane en boucle de redémarrage)
- Symptôme : `kubeadm init` expire après 4 minutes ; etcd, kube-apiserver et kube-controller-manager redémarrent (ATTEMPT 7 et plus).
- Diagnostic : `crictl ps -a`, `journalctl -u kubelet`, et `grep SystemdCgroup /etc/containerd/config.toml` ne renvoie rien.
- Cause : le fichier /etc/containerd/config.toml était vide. Le playbook ne le générait pas (condition `creates:`), donc containerd restait en cgroupfs alors que le kubelet est en systemd.
- Correction : génération conditionnelle de la configuration, SystemdCgroup = true, image pause 3.9, puis `kubeadm reset` complet et nouvel init.
- Prévention : tâches idempotentes dans playbooks/common.yaml.
- Capture : sortie de `grep -E "SystemdCgroup|sandbox_image" /etc/containerd/config.toml` avant et après.

## Panne n°2 – Flannel ne s'installe pas (connection refused sur le port 6443)
- Symptôme : `kubectl apply` de Flannel échoue, `dial tcp 10.10.0.x:6443: connect: connection refused`.
- Diagnostic : `ss -ltnp | grep 6443` vide, composants en Exited.
- Cause : l'API server était arrêté, le cluster était resté sur l'ancien init jamais nettoyé.
- Correction : `kubeadm reset -f`, suppression de /etc/kubernetes et /var/lib/etcd, nouvel init.
- Prévention : tâche `kubectl get --raw /readyz` (30 essais) avant Flannel.
- Capture : message d'erreur du playbook, puis `kubectl get nodes` en Ready.

## Panne n°3 – kubeadm join très long (TLS bootstrap en timeout)
- Symptôme : join des workers abandonné après 8 minutes, `context deadline exceeded`.
- Diagnostic : `kubectl get csr` (Approved,Issued après 7 minutes) et `uptime` : load average 12 pour 2 vCPU.
- Cause : control plane saturé, signature du certificat très lente.
- Correction : les workers ont fini par rejoindre le cluster, aucun rejeu nécessaire.
- Prévention : `--discovery-timeout 15m`, et demander 4 vCPU pour le control plane.
- Capture : `kubectl get nodes` et `uptime`.

## Panne n°4 (bonus) – curl vers le NodePort expire
- Symptôme : `curl: (28) Failed to connect` sur 10.10.0.123:30080.
- Cause : l'adresse du control plane avait changé (10.10.0.93).
- Correction : utiliser l'INTERNAL-IP de `kubectl get nodes -o wide`.

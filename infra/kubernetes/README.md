# Pôle P2 – Installation de Kubernetes sur les VM OpenStack

Guide pas à pas pour la plateforme du projet (pas pour les tests locaux).
Tout ce qui est écrit `A_REMPLIR_...` est une valeur à obtenir de **P1** (OpenStack) ou de l'équipe.

## 0. Ce qu'il faut recevoir de P1 avant de commencer

| Information | Fichier où la mettre |
|---|---|
| Fichier `clouds.yaml` ou `openrc` du projet de l'équipe | `openstack/00-variables.sh` (`OS_CLOUD`) |
| Nom de l'image cloud (Ubuntu 24.04 recommandé) | `IMG` |
| Nom du réseau tenant (`10.10.0.0/24`) et du routeur | `NET` |
| Nom du réseau externe (pool des floating IP) | `EXT_NET` |
| Adresse d'où nous administrons (SSH / kubectl) | `ADMIN_CIDR` |
| Adresse de la VM k6 (hors OpenStack) | `K6_CIDR` |
| **MTU du réseau tenant** (1450 attendu) | vérification étape 7 |
| Noms des 2 computes (si nous sommes admin) | `COMPUTE_1`, `COMPUTE_2` |
| Qui crée les VM : nous ou P1 ? | étape 3 |

## 1. Poste d'administration

```bash
sudo apt install -y ansible python3-pip
pip install python-openstackclient
ansible-galaxy collection install ansible.posix community.general   # au cas où
openstack project list     # vérifie que les identifiants fonctionnent
```

## 2. Flavors (droits admin, sinon demander à P1)

```bash
cd infra/kubernetes/openstack
./01-flavors.sh
```
Dimensionnement retenu : **CP 2 vCPU / 6 Go / 40 Go** ; **workers 4 vCPU / 6 Go / 50 Go chacun** (16 Go par compute, 2 cœurs physiques : les 12 Go du document v0 ne tiennent pas).

## 3. Groupe de sécurité et VM

```bash
./02-security-group.sh     # règles du document d'architecture (22, 6443, 10250, 2379-2380, UDP 8472, ICMP, NodePort)
./03-create-vms.sh         # k8s-cp-1, k8s-w1..w3 + floating IP
```
Placement visé : CP + W1 sur le compute 1, W2 + W3 sur le compute 2.

**Si `No valid host was found`** : la capacité réelle des computes est insuffisante (le quota n'est pas la capacité). Vérifier `openstack hypervisor show` et le ratio `cpu_allocation_ratio` avec P1.

## 4. Vérifier l'accès et le réseau

```bash
openstack server list -c Name -c Status -c Networks
ssh ubuntu@<FIP_CP>
# depuis le CP :
ping -c 2 <IP_PRIVEE_W1>
nproc; free -h; lsblk
ping -c 2 8.8.8.8
curl -I https://pkgs.k8s.io
```

## 5. Remplir l'inventaire et les versions

- `inventory/hosts.yaml` : FIP du CP, IP privées des 4 nœuds, utilisateur SSH, clé privée.
- `versions.yaml` : **valider** Kubernetes / Flannel / cert-manager contre la matrice KServe v0.14.0 avant de figer.

```bash
cd infra/kubernetes
ansible all -i inventory/hosts.yaml -m ping
```

## 6. Installer Kubernetes (kubeadm + Ansible, ADR-005)

```bash
ansible-playbook -i inventory/hosts.yaml playbooks/site.yaml
```
Ce que fait `site.yaml`, dans l'ordre :
1. `common.yaml` : swap désactivé, modules `overlay`/`br_netfilter`, sysctl, containerd (`SystemdCgroup=true`), kubelet/kubeadm/kubectl figés (`apt hold`).
2. `control-plane.yaml` : `kubeadm init` avec fichier de configuration (CIDR pods `10.244.0.0/16`, services `10.96.0.0/12`, FIP dans les `certSANs`, `systemReserved`), puis **CNI Flannel (ADR-006)**.
3. `workers.yaml` : `kubeadm join` des 3 workers, attente des 4 nœuds `Ready`.
4. `addons.yaml` : namespaces + quotas + RBAC, **local-path-provisioner par défaut (ADR-007)**, metrics-server, **cert-manager** + ClusterIssuer auto-signé.

Les playbooks sont rejouables. Pour repartir de zéro : `sudo kubeadm reset -f` sur chaque nœud, puis relancer.

**Plan B (ADR-005)** si kubeadm est instable : `ansible-playbook -i inventory/hosts.yaml playbooks/k3s-planb.yaml`, puis mettre à jour les ADR 005/006/007.

## 7. Vérifier le CNI et la MTU (point critique)

Sur le CP :
```bash
kubectl get nodes -o wide                  # 4 nœuds Ready
kubectl get pods -A                        # tout Running (CoreDNS compris)
ip link show | grep -E "ens|eth|flannel"   # flannel.1 doit valoir MTU(eth0) - 50
```
Test inter-nœuds (adapter l'IP d'un pod situé sur un autre nœud) :
```bash
kubectl run t --rm -it --image=busybox --restart=Never -- ping -M do -s 1372 <IP_POD_AUTRE_NOEUD>
```
Si ça bloque (TLS, pulls d'images) : ajuster la MTU dans le ConfigMap `kube-flannel-cfg` avec la valeur fournie par P1, puis redémarrer les pods `kube-flannel`.

## 8. Stockage (K8S-3)

```bash
kubectl get sc                                          # local-path (default)
kubectl apply -f manifests/tests/k8s3-persistence.yaml
kubectl exec test-pvc-pod -- cat /data/test.txt         # "persistant"
kubectl delete pod test-pvc-pod
kubectl apply -f manifests/tests/k8s3-persistence.yaml  # le PVC existe déjà
kubectl exec test-pvc-pod -- cat /data/test.txt         # toujours "persistant"
kubectl delete -f manifests/tests/k8s3-persistence.yaml
```
Limite à documenter : les volumes local-path sont **liés à un nœud** (pas de réplication ni de snapshots).

## 9. metrics-server et HPA

```bash
kubectl top nodes
kubectl apply -f manifests/tests/hpa-housing.yaml   # quand l'InferenceService existe (P4)
kubectl get hpa -n models -w
```
Choix assumé : `--kubelet-insecure-tls` (certificats kubelet auto-signés).

## 10. Exposition (ingress)

MVP en RawDeployment : **NodePort** (`manifests/ingress/nodeport-housing.yaml`, port 30080, ouvert au groupe de sécurité pour la VM k6). ingress-nginx n'est plus maintenu depuis mars 2026 ; Kourier arrive avec Knative au Niveau 2.
```bash
kubectl apply -f manifests/ingress/nodeport-housing.yaml   # après création de l'InferenceService
# depuis la VM k6 :
curl -X POST http://<FIP_WORKER>:30080/v1/models/<MODELE>:predict -d @payload.json
```
Vérifier aussi qu'un port non autorisé est bien refusé.

## 11. cert-manager

Déjà installé par `addons.yaml` (version `cert_manager_version`).
```bash
kubectl get pods -n cert-manager      # 3 pods Running
kubectl get clusterissuer             # selfsigned-issuer   True
```

## 12. MLflow en local (stack Docker Compose, dossier `ml/`)

Sur la machine hôte du pôle ML :
```bash
cd ml
cp .env.example .env        # remplir POSTGRES_PASSWORD, S3_ACCESS_KEY, S3_SECRET_KEY
docker compose up -d --build
docker compose ps
```
- MLflow : http://127.0.0.1:5000
- Console RustFS : http://127.0.0.1:9001 (bucket `mlflow` créé automatiquement)
- Client : `export MLFLOW_TRACKING_URI=http://127.0.0.1:5000`, Python 3.12, `pip install -r requirements.txt`.

Ensuite (hors de ce guide, avec P3) : déployer ces mêmes services dans le namespace `mlops` du cluster (PVC local-path + Secrets), puis fournir à P4 le Secret S3 via `manifests/rbac/s3-secret.yaml.template`.

## 13. Recette finale

Lancer `scripts/verify.sh` sur le CP, puis cocher :
- [ ] 4 nœuds `Ready`, versions identiques à `versions.yaml`
- [ ] DNS et trafic pod-à-pod inter-nœuds OK, MTU vérifiée
- [ ] K8S-3 : le PVC survit au redémarrage du pod
- [ ] `kubectl top` OK, HPA 1 → 5 réplicas sous charge k6
- [ ] k6 (hors OpenStack) atteint le NodePort via la floating IP, un port non listé est refusé
- [ ] cert-manager et ClusterIssuer `True`
- [ ] Rejeu complet depuis zéro (`kubeadm reset` puis `site.yaml`)

## 14. Ce que je dis au professeur

**Fait (fichiers prêts dans le dépôt) :**
- Procédure complète et automatisée : création des flavors, groupe de sécurité (règles du document), VM, puis Ansible pour kubeadm, Flannel, local-path, metrics-server, namespaces/quotas/RBAC, cert-manager.
- Environnement MLflow local (MLflow 3.17.2, PostgreSQL 16, RustFS) en Docker Compose.
- Premiers tests réalisés en local : k3s mono-nœud (HPA et montée en charge avec k6, Prometheus/Grafana) et kind (cert-manager, KServe).

**Pas encore fait (honnêteté) :**
- Le déploiement sur les VM OpenStack du projet : il dépend de P1 (OpenStack, réseau externe, floating IP, MTU).
- Les chiffres de performance du Proxmox (≈ 658 req/s) ne seront pas comparables à ceux d'OpenStack.

**Décisions à annoncer :**
- Dimensionnement corrigé : CP 2 vCPU / 6 Go, workers 4 vCPU / 6 Go (16 Go par compute).
- NodePort pour le MVP (ingress-nginx n'est plus maintenu), Kourier au Niveau 2.
- Cinder désactivé, local-path comme stockage.

**Besoins vis-à-vis de P1 :** réseau externe (CIDR, passerelle, floating IP), MTU du tenant, accès Internet sortant des VM, capacité réelle des computes, projet dédié.

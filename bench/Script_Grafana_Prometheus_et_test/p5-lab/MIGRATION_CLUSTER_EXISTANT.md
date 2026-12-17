# Migration P5 vers un cluster Kubernetes existant (kubeadm/RKE2)

Ce guide concerne l'infrastructure décrite dans le diagnostic du 17 décembre 2026 :
le control-plane `cp` héberge déjà kubeadm, kubelet, etcd et containerd. Le projet
P5 doit réutiliser ce cluster ; il ne doit pas installer une deuxième distribution.

## 1. Récupérer le control-plane si k3s a été lancé par erreur

Sur `lab-k8s`, depuis la racine du dépôt P5 :

```bash
bash scripts/00_recover_kubeadm_k3s_collision.sh
```

Le script demande confirmation, arrête et désactive uniquement `k3s.service`, puis
attend que l'API kubeadm réponde. Il ne lance jamais `k3s-uninstall.sh` et ne
supprime ni les règles CNI/iptables, ni les interfaces réseau, ni containerd.

Vérifier ensuite :

```bash
sudo ss -ltnp 'sport = :6443'
kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes -o wide
```

Le port 6443 doit être repris par l'API kubeadm et `kubectl get nodes` doit
répondre. Si ce n'est pas le cas, arrêter la procédure P5 et consulter :

```bash
sudo journalctl -u kubelet -n 100 --no-pager
sudo journalctl -u containerd -n 100 --no-pager
```

**Ne pas lancer** `/usr/local/bin/k3s-uninstall.sh` ni `k3s-killall.sh` sur ce
control-plane partagé : ces scripts peuvent modifier des règles réseau utilisées
par le cluster kubeadm.

## 2. Vérifier la configuration locale

Le `config.env` livré est prérempli avec les valeurs connues du diagnostic :

```bash
K8S_MODE=existing
K8S_IP=192.168.200.130
K8S_SSH_USER=debian
LOAD_SSH_USER=user
LOAD_IP=192.168.122.84
APP_NAMESPACE=p5-lab
MONITORING_NAMESPACE=p5-monitoring
```

Confirmer impérativement que `LOAD_IP` correspond toujours à la machine `test`.
Les clés dédiées `K8S_SSH_KEY` et `LOAD_SSH_KEY` restent facultatives : si elles
sont vides, le script réutilise `SSH_KEY`.

Depuis le poste qui lance `install.sh`, les deux connexions doivent répondre :

```bash
ssh debian@192.168.200.130 'sudo -n true'
ssh user@192.168.122.84 'sudo -n true'
```

Adapter la deuxième commande si l'adresse de `test` a changé. Les utilisateurs
SSH doivent disposer de sudo sans mot de passe, nécessaire aux étapes système.

## 3. Image applicative : registre commun requis

Dans un cluster kubeadm multi-nœuds, une image construite sur le control-plane
n'est pas automatiquement présente sur les workers. Avant l'étape `app`, renseigner
`APP_IMAGE_REGISTRY` dans `config.env` avec un registre TLS joignable par tous les
nœuds, par exemple :

```bash
APP_IMAGE_REGISTRY=registry.example.org/p5
APP_IMAGE_PULL_SECRET=
```

Puis s'authentifier depuis `lab-k8s` (`podman login <hôte>` ou `docker login
<hôte>`). Pour un registre privé, créer le namespace et son marqueur P5 avant le
Secret d'authentification :

```bash
kubectl create namespace p5-lab
kubectl -n p5-lab create configmap p5-project-ownership \
  --from-literal=owner=p5-lab --from-literal=purpose=application
kubectl -n p5-lab create secret generic p5-registry \
  --from-file=.dockerconfigjson="$HOME/.docker/config.json" \
  --type=kubernetes.io/dockerconfigjson
```

Avec Podman, le fichier d'authentification se trouve généralement dans
`~/.config/containers/auth.json`. Dans ce cas, utiliser ce chemin à la place du
fichier Docker. Enfin, définir `APP_IMAGE_PULL_SECRET=p5-registry`.

Le projet refuse de créer le Deployment sans registre en mode `existing`, pour
éviter un `ImagePullBackOff` lorsque le scheduler place le pod sur un worker.

## 4. Installation

Après configuration du registre :

```bash
./install.sh
```

Si le registre n'est pas encore prêt, installer uniquement la base, le monitoring
et le générateur de charge :

```bash
./install.sh --only base,monitoring,load
```

Dans ce cas, l'application témoin et son ServiceMonitor ne sont pas déployés ; le
dashboard MLOps ne montrera donc pas encore les métriques HTTP de cette application.
Après configuration du registre, lancer :

```bash
./install.sh --only app,monitoring,verify
```

## 5. Périmètre et protections

En mode `existing` :

- aucun service k3s n'est installé ou démarré ;
- aucun upgrade système n'est lancé ;
- kubelet, containerd, etcd, CNI et les fichiers `/etc/kubernetes` sont conservés ;
- les namespaces P5 sont `p5-lab` et `p5-monitoring` par défaut ;
- un namespace déjà occupé et non marqué P5 est refusé ;
- la release Helm P5 est `p5-kps` ;
- les port-forward d'autres équipes ne sont jamais arrêtés ;
- `./install.sh --clean` ne retire que les ressources P5 reconnues et ne désinstalle
  pas Kubernetes, containerd, Helm ou Docker partagés.

L'installation de `kube-prometheus-stack` crée néanmoins des ressources à portée
cluster (RBAC, CRD, DaemonSets). Elle nécessite donc l'autorisation de l'administrateur
du cluster et des droits suffisants. Le projet ne peut pas garantir ces droits à
partir des seuls fichiers locaux.

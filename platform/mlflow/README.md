# Pile MLflow sur Kubernetes (pôle P3)

PostgreSQL (backend store, ADR-003), RustFS (artefacts S3, ADR-004) et le serveur
MLflow, dans le namespace `mlops`. Versions identiques à `versions.yaml`.
Le namespace `mlops`, son quota et sa LimitRange sont créés par P2
(`infra/kubernetes/manifests/namespaces` et `quotas`) : ils doivent exister avant le
déploiement.

| Composant | Objet | Accès |
|---|---|---|
| PostgreSQL 16.15 | StatefulSet + PVC 2 Gi | `postgres:5432` (interne) |
| RustFS 1.0.6 | StatefulSet + PVC 5 Gi | `http://rustfs.mlops.svc.cluster.local:9000` (S3, utilisé aussi par KServe) |
| Bucket `mlflow` | Job (rc v0.1.37) | — |
| MLflow 3.17.2 | Deployment (2 workers, jobs désactivés) | NodePort **30501** : `http://<IP d'un nœud>:30501` |

Ressources demandées au total : ~0,5 vCPU et ~1 Gio (requests), d'après les mesures
de l'ADR-004. Les volumes utilisent la StorageClass par défaut (local-path, ADR-007).

## Déployer

```bash
# 1. Image du serveur MLflow (pilote PostgreSQL + client S3 figés, non-root)
docker build -t mlops/mlflow-server:3.17.2-2 platform/mlflow/image
#    puis la pousser dans le registry du cluster (10.10.0.93:30500), via un tunnel SSH :
ssh -f -N -L 30500:10.10.0.93:30500 debian@192.168.200.130
docker tag mlops/mlflow-server:3.17.2-2 localhost:30500/mlops/mlflow-server:3.17.2-2
docker push localhost:30500/mlops/mlflow-server:3.17.2-2

# 2. Identifiants (jamais dans Git)
cp platform/mlflow/secret.env.example platform/mlflow/secret.env   # puis éditer

# 3. Déploiement et vérification
kubectl apply -k platform/mlflow
platform/mlflow/tests/check.sh           # sur la cible : check.sh http://<IP nœud>:30501
```

Les fichiers de test sont dans `tests/` (non déployés par `kubectl apply -k`).
`tests/check.sh` attend les pods, lance le smoke test de bout en bout via le NodePort,
puis vérifie la persistance (K8S-3) en supprimant le pod PostgreSQL.

## Utiliser depuis un poste hors cluster

```bash
export MLFLOW_TRACKING_URI=http://<IP d'un nœud>:30501
export MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false   # obligatoire (ADR-004)
cd ml && uv run python src/hello_run.py
```

Les clients ne parlent qu'au serveur MLflow : aucun identifiant S3 n'est nécessaire
sur le poste. Sur OpenStack, le groupe de sécurité n'ouvre que le port 22 : passer
par un tunnel SSH (`ssh -f -N -L 30501:10.10.0.93:30501 debian@192.168.200.130`,
puis `MLFLOW_TRACKING_URI=http://localhost:30501`).

## Accéder directement à RustFS depuis un poste

Inutile pour entraîner : les clients passent par MLflow. Utile pour vérifier les
artefacts, ou pour tester un chargement de modèle comme le fait le serving (P4).

RustFS n'est pas exposé hors du cluster (Service ClusterIP) : un second tunnel SSH
vise l'IP de son Service.

```bash
# Sur le CP : IP du Service RustFS
kubectl -n mlops get svc rustfs -o jsonpath='{.spec.clusterIP}{"\n"}'

# Sur le poste, depuis la racine du dépôt (<IP_RUSTFS> = valeur ci-dessus)
ssh -f -N -o ExitOnForwardFailure=yes \
  -L 30501:10.10.0.93:30501 -L 9000:<IP_RUSTFS>:9000 debian@192.168.200.130

export MLFLOW_TRACKING_URI=http://localhost:30501
export MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false
export MLFLOW_S3_ENDPOINT_URL=http://localhost:9000
export AWS_ACCESS_KEY_ID=$(grep '^RUSTFS_ACCESS_KEY=' platform/mlflow/secret.env | cut -d= -f2)
export AWS_SECRET_ACCESS_KEY=$(grep '^RUSTFS_SECRET_KEY=' platform/mlflow/secret.env | cut -d= -f2)
export AWS_DEFAULT_REGION=us-east-1

# Test : lister les premiers artefacts du bucket mlflow
cd ml && uv run python -c "import boto3, os
s3 = boto3.client('s3', endpoint_url=os.environ['MLFLOW_S3_ENDPOINT_URL'])
for o in s3.list_objects_v2(Bucket='mlflow', Prefix='mlflow-artifacts/', MaxKeys=10).get('Contents', []):
    print(o['Key'], o['Size'])"
```

Les clés viennent de `secret.env` (hors Git) : ne pas les recopier ailleurs. Les
variables ne valent que pour le terminal courant.

## Points d'attention

- `MLFLOW_SERVER_ALLOWED_HOSTS` : par défaut MLflow refuse les en-têtes Host autres
  que localhost et les IP privées, donc le nom du Service (`mlflow.mlops.svc…`)
  utilisé par les autres pods. La liste est étendue dans `mlflow.yaml`.
- Les volumes local-path sont liés à un nœud : si ce nœud est perdu, les données
  le sont aussi (ADR-007). Sauvegarde : `pg_dump` et copie du bucket.
- Le Job `create-bucket` s'efface 10 min après sa fin ; réappliquer la pile le recrée
  (création idempotente).
- Quota `mlops` (limits.cpu = 2) : la pile en utilise exactement 2 (PostgreSQL et
  RustFS 400m, Job 200m, MLflow 1). D'où `strategy: Recreate` pour MLflow : un
  RollingUpdate ajouterait un pod et dépasserait le quota.
- Les VM du cluster tournent en émulation QEMU/TCG (lente) : sondes de démarrage
  larges (jusqu'à 15 min pour MLflow), `check.sh` attend en conséquence.
- Le registry `10.10.0.93:30500` n'est pas décrit dans ce dépôt (installé à la main
  sur le cluster) : la pile en dépend pour l'image MLflow.

## Supprimer

```bash
kubectl delete -k platform/mlflow    # le namespace et les PVC des StatefulSets sont conservés
kubectl -n mlops delete pvc --all    # pour tout effacer
```

## Cluster de développement local (kind)

```bash
kind create cluster --name p3 --config platform/mlflow/tests/kind.yaml
# Même namespace et même quota que sur la cible (manifests de P2)
kubectl apply -f infra/kubernetes/manifests/namespaces/ -f infra/kubernetes/manifests/quotas/
# Même nom d'image que sur la cible (voir kustomization.yaml)
docker tag mlops/mlflow-server:3.17.2-2 10.10.0.93:30500/mlops/mlflow-server:3.17.2-2
kind load docker-image 10.10.0.93:30500/mlops/mlflow-server:3.17.2-2 --name p3
```

Le NodePort 30501 est publié sur `http://localhost:30501`.

**Validation** : sur kind uniquement à ce jour ; à rejouer sur le cluster OpenStack.

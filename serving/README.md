# Pôle P4 — Model Serving (`housing-sklearn`)

## 1. Résumé Exécutif & Décision Architecturale (Bascule vers le Plan B — ADR-008)

Ce répertoire contient l'implémentation, la conteneurisation et la documentation d'exploitation du service d'inférence **California Housing (`housing-sklearn`)** déployé dans le namespace `models`.

Initialement envisagé avec **KServe (`RawDeployment`)**, le déploiement sur notre cluster cible OpenStack (3 nœuds Debian 12 : `cp`, `worker1`, `worker2`) a mis en évidence une saturation critique du plan de contrôle. Conformément au Plan B prévu dans l'**[ADR-008](../docs/adr/ADR-008-Moteur&Mode-de-serving-Kserve.md)**, nous avons acté la bascule vers un **microservice d'inférence léger FastAPI + scikit-learn**, tout en conservant **strictement le contrat d'API REST KServe V1** (`/v1/models/housing-sklearn:predict` et `/v1/models/housing-sklearn`) afin de garantir une transparence totale pour les pôles **P1/P2 (Infra/Kubernetes/Ingress)**, **P3 (MLflow/RustFS)** et **P5 (Tests de charge `k6` & Observabilité)**.

---

## 2. Justification Technique : Pourquoi KServe a été écarté sur le Cluster OpenStack

Bien que KServe fonctionne sur un environnement de test local mono-nœud (`kind`), son déploiement sur l'infrastructure OpenStack du projet a provoqué une dégradation sévère de la disponibilité du cluster :

| Critère | Plan A : KServe (`v0.14.0` RawDeployment) | Plan B : FastAPI + `scikit-learn` (ADR-008) |
| :--- | :--- | :--- |
| **Impact Control Plane (`cp`)** | **Saturation critique (`load average > 20`)** : multiplication des CRDs (`inferenceservices`, `servingruntimes`, etc.), webhooks TLS (`cert-manager`) et boucles de réconciliation `kube-apiserver` / `etcd`. | **Empreinte quasi nulle** : utilisation native des ressources standards Kubernetes (`Deployment`, `Service`, `Ingress`) sans aucun contrôleur ni CRD supplémentaire. |
| **Temps de réponse `kubectl`** | Timeouts fréquents sur l'API Server lors des opérations CRUD. | Réponse quasi instantanée (généralement < 50 ms). |
| **Empreinte Mémoire / CPU Pod** | Overhead important (sidecars, storage-initializer KServe, webhooks). | **100m CPU / 256Mi RAM** demandés (limite `500m` / `512Mi`). |
| **Compatibilité API REST** | Protocole KServe V1 (`/v1/models/<name>:predict`). | **Compatible avec le contrat REST KServe V1** (`/v1/models/housing-sklearn:predict` et `/v1/models/housing-sklearn`). |
| **Intégration S3 / RustFS (P3)** | Via `storageUri` et annotations `ServiceAccount`. | Chargement natif `boto3` (`.skops` et `.joblib`) + **mode autonome par défaut** tant que `S3_KEY` n'est pas configurée. |

### Preuves & Mesures Relevées lors de l'Incident
1. **Saturation mesurée :** Lors de l'installation des CRDs et du contrôleur KServe, la charge système (`uptime`) sur `cp` (`10.10.0.93`) a dépassé **`20.18`** (avec `load average: 14.84, 16.46, 16.45` encore en phase de décroissance après arrêt).
2. **Remédiation :** Suppression complète des `ValidatingWebhookConfiguration`, `MutatingWebhookConfiguration`, des CRDs `*.serving.kserve.io` et du namespace `kserve`, permettant un retour rapide à la normale du plan de contrôle.
3. **Conclusion :** Sur un cluster académique/staging à ressources maîtrisées, **le Plan B offre une meilleure disponibilité, une latence plus faible et une maintenabilité supérieure**, sans sacrifier aucune exigence fonctionnelle du cahier des charges.

---

## 3. Architecture du Service & Stratégie de Chargement (Anticipation P3)

```text
Client / k6 / Évaluateur
         │
         ▼
  Traefik Ingress (:30080)  ──►  Service ClusterIP (housing-sklearn:80)
  (ou NodePort :30081)                    │
                                          ▼
                            Pod FastAPI (housing-sklearn:8080)
                                          │
                    ┌─────────────────────┴─────────────────────┐
                    ▼ (Si S3_KEY défini — Mode Nominal P3)     ▼ (Si S3_KEY vide — Mode Autonome)
       RustFS S3 (http://rustfs.mlops.svc:9000)      Pipeline scikit-learn embarqué
       Chargement dynamique .skops / .joblib         StandardScaler + Ridge(alpha=1.0)
```

### Double Mode de Chargement du Modèle (`serving/app/main.py`)
Pour éviter tout blocage inter-équipes pendant le déploiement de la stack MLflow/RustFS par le Pôle P3, le conteneur implémente deux modes au démarrage (`@app.on_event("startup")`) :

1. **Mode Nominal (Intégration RustFS / MLflow — P3) :** Dès que la variable d'environnement `S3_KEY` est renseignée (non vide), le service télécharge l'artefact depuis le bucket `mlflow` sur RustFS (`http://rustfs.mlops.svc:9000`, région `us-east-1`).
   - Supporte nativement **`skops` (`0.16.0`)** (format par défaut de MLflow 3.17.2 utilisé dans `ml/src/ridge.py`, `ml/src/random_forest.py`, `ml/src/init_linear.py` et `ml/src/init_random_forest.py`) ainsi que **`joblib` (`1.4.2`)**.
   - Comportement **fail-fast** : si `S3_KEY` est défini mais que RustFS est injoignable, les identifiants invalides ou la clé absente, le démarrage échoue explicitement (le pod ne passe pas `Ready`) afin d'éviter de servir silencieusement un mauvais modèle. Pour revenir au mode autonome, il suffit de vider `S3_KEY=""`.
2. **Mode Autonome (Garantie de Démo / Pré-P3) :** Si `S3_KEY` est vide (`""`), le service entraîne automatiquement au démarrage un pipeline `StandardScaler + Ridge(alpha=1.0)` sur les 8 variables du dataset California Housing (`sklearn.datasets.fetch_california_housing`), garantissant une API immédiatement opérationnelle pour les démonstrations et les tests `k6`.

---

## 4. Structure des Fichiers (`serving/`)

```text
serving/
├── app/
│   ├── Dockerfile              # Image légère python:3.11-slim exposant le port 8080
│   ├── main.py             # API FastAPI compatible KServe V1 + client S3 RustFS (skops/joblib)
│   └── requirements.txt    # Dépendances figées (fastapi, uvicorn, scikit-learn, skops, boto3)
├── deployment-planb.yaml       # Manifestes K8s Plan B : Deployment, ClusterIP, NodePort 30081 & Ingress Traefik
├── test-iris.yaml              # Archive Plan A : manifeste InferenceService KServe (validation locale kind)
├── predict-iris.json           # Archive Plan A : payload JSON de test pour sklearn-iris
└── README.md                   # Documentation technique, guide d'exploitation et guide d'intégration P3
```

> **Note :** Les manifestes Kubernetes du Plan B (`Deployment` `housing-sklearn`, `Service` ClusterIP, `Service` NodePort `30081` et `Ingress` Traefik dans le namespace `models`) sont appliqués côté `cp` (référencés sous `deployment-planb.yaml` ci-dessous).

---

## 5. Guide de Déploiement & Exploitation (Pour l'Équipe)

### 5.1. Build & Push vers le Registry Privé (`10.10.0.93:30500`)

Depuis un poste développeur disposant de Docker (via tunnel SSH vers le réseau privé OpenStack si le port `30500` n'est pas exposé publiquement) :

```bash
# 1. Ouvrir le tunnel SSH vers le registry interne du cluster
ssh -f -N -L 30500:10.10.0.93:30500 debian@192.168.200.130

# 2. Construire et pousser l'image
cd serving/app
docker build -t localhost:30500/housing-sklearn:v1 .
docker push localhost:30500/housing-sklearn:v1

# 3. Vérifier la présence dans le catalogue
curl -s http://localhost:30500/v2/_catalog
# Attendu : {"repositories":["housing-sklearn"]}
```

> **Note infrastructure (`containerd`) :** Les nœuds `worker1` (`10.10.0.74`) et `worker2` (`10.10.0.11`) sont déjà configurés via `/etc/containerd/certs.d/10.10.0.93:30500/hosts.toml` pour autoriser le pull HTTP sur le registry interne `10.10.0.93:30500`.

### 5.2. Déploiement sur Kubernetes (`debian@cp`)

```bash
kubectl apply -f serving/deployment-planb.yaml
kubectl rollout status deployment/housing-sklearn -n models
kubectl get pods,svc,ingress -n models
```

---

## 6. Guide d'Intégration Complet pour le Pôle P3 (MLflow / RustFS)

Cette section rassemble tout le contexte technique nécessaire au Pôle P3 pour déployer sa stack (`platform/mlflow/`) sur le cluster OpenStack et brancher son modèle champion (`california-housing@champion`) sur le service `housing-sklearn`.

### 6.1. Infrastructure déjà prête pour P3 & Alerte de Conflit sur le Port `30500`

1. **Registry privé immédiatement utilisable pour l'image MLflow (`mlops/mlflow-server:3.17.2-2`) :**
   Dans `platform/mlflow/README.md`, il restait à définir le registre du cluster pour pousser l'image MLflow. Vous pouvez utiliser directement le registry privé en place sur `10.10.0.93:30500` :
   ```bash
   # Depuis un poste avec Docker + tunnel SSH : ssh -f -N -L 30500:10.10.0.93:30500 debian@192.168.200.130
   docker build -t localhost:30500/mlops/mlflow-server:3.17.2-2 platform/mlflow/image
   docker push localhost:30500/mlops/mlflow-server:3.17.2-2
   ```
   Puis dans `platform/mlflow/kustomization.yaml`, référencer l'image via `newName: 10.10.0.93:30500/mlops/mlflow-server` (les workers tirent déjà depuis ce registry en HTTP).

2. **Point d'attention critique — Conflit de port `30500` :**
   `platform/mlflow/mlflow.yaml` déclare actuellement `nodePort: 30500` pour le service `mlflow`. Or, dans Kubernetes, un NodePort est alloué sur l'ensemble des nœuds du cluster (cp, worker1, worker2), et le port 30500 est déjà réservé par le Service du registry privé (10.10.0.93:30500).
   - **Action requise côté P3 avant `kubectl apply -k platform/mlflow` :** déplacer le NodePort MLflow sur un port libre (ex. `30501`) ou exposer MLflow via un `Ingress` Traefik (port `30080`).

### 6.2. Variables d'Environnement & Correspondance avec `platform/mlflow`

Le conteneur `housing-sklearn` (namespace `models`) lit les variables suivantes (définies dans `serving/app/main.py`) :

| Variable `housing-sklearn` (`models`) | Valeur par défaut dans `main.py` | Correspondance côté P3 (`platform/mlflow` — namespace `mlops`) |
| :--- | :--- | :--- |
| `MODEL_NAME` | `housing-sklearn` | Nom exposé dans `/v1/models/<MODEL_NAME>:predict` (contrat KServe V1 pour P5). |
| `S3_ENDPOINT` | `http://rustfs.mlops.svc:9000` | Service `rustfs` dans `platform/mlflow/rustfs.yaml` (`rustfs.mlops.svc:9000` ou `rustfs.mlops.svc.cluster.local:9000`). |
| `S3_BUCKET` | `mlflow` | Bucket créé par `platform/mlflow/bucket-job.yaml` (`rc bucket create rustfs/mlflow`). |
| `S3_KEY` | `""` *(mode autonome)* | Clé S3 de l'artefact MLflow 3.17.2 : `mlflow-artifacts/<experiment_id>/models/m-<model_id>/artifacts/model.skops`. |
| `AWS_ACCESS_KEY_ID` | `mlflow-access` | Clé `RUSTFS_ACCESS_KEY` du Secret `mlflow-secrets` (`platform/mlflow/secret.env.example`). |
| `AWS_SECRET_ACCESS_KEY` | `""` | Clé `RUSTFS_SECRET_KEY` du Secret `mlflow-secrets` (ne **jamais** committer dans Git). |

> **Région S3 :** `main.py` configure `boto3` avec `region_name="us-east-1"`, ce qui correspond exactement à `--region us-east-1` dans `platform/mlflow/bucket-job.yaml` et `AWS_DEFAULT_REGION=us-east-1` dans `platform/mlflow/mlflow.yaml`.

### 6.3. Format des Artefacts MLflow 3.17.2 (`skops` & `joblib`)

- MLflow `3.17.2` (configuré avec `--artifacts-destination s3://mlflow/mlflow-artifacts` dans `platform/mlflow/mlflow.yaml`) enregistre les modèles scikit-learn au format **`model.skops`** sous le préfixe :
  ```text
  mlflow-artifacts/<experiment_id>/models/m-<model_id>/artifacts/model.skops
  ```
- **Chargement automatique des types `skops` :** Dans `ml/src/random_forest.py` et `ml/src/init_random_forest.py`, les forêts aléatoires nécessitent `skops_trusted_types=["sklearn.tree._tree.Tree"]`. Côté serving (`serving/app/main.py`), nous détectons et validons dynamiquement les types via `sio.get_untrusted_types(file=tmp.name)` puis `sio.load(tmp.name, trusted=trusted)` : **les modèles `LinearRegression`, `Ridge` (`Pipeline`) et `RandomForestRegressor` sont donc tous pris en charge sans modification du code.**
- Si un artefact est sérialisé en `.joblib` (ou tout suffixe autre que `.skops`), `main.py` bascule automatiquement sur `joblib.load`.

### 6.4. Comment Récupérer le `S3_KEY` du Champion MLflow et le Brancher

#### Étape 1 — Identifier la clé S3 exacte du modèle `california-housing@champion`

**Option A — Via Python / `MlflowClient` (depuis `ml/` avec `MLFLOW_TRACKING_URI` configuré) :**
```bash
cd ml
uv run python -c '
from mlflow import MlflowClient
c = MlflowClient()
mv = c.get_model_version_by_alias("california-housing", "champion")
print("version :", mv.version)
print("run_id  :", mv.run_id)
print("source  :", mv.source)
if mv.source.startswith("models:/"):
    lm = c.get_logged_model(mv.source.split("models:/", 1)[1])
    print("artifact_location :", lm.artifact_location)
'
```
L'`artifact_location` est de la forme `mlflow-artifacts:/<exp_id>/models/m-<model_id>/artifacts` (ou `s3://mlflow/mlflow-artifacts/...`). La valeur à passer à `S3_KEY` est le chemin relatif dans le bucket `mlflow`, par exemple :
```text
mlflow-artifacts/1/models/m-0123456789abcdef/artifacts/model.skops
```

**Option B — Directement dans RustFS (console port `9001` ou client `rc`) :**
```bash
# Lister les artefacts présents dans le bucket mlflow depuis un pod ou en local
rc ls --recursive rustfs/mlflow/mlflow-artifacts
```

#### Étape 2 — Injecter la configuration S3 dans `housing-sklearn` (sans rebuilder l'image)

> **Sécurité & Namespaces :** Le Secret `mlflow-secrets` de P3 vit dans le namespace `mlops`, alors que le serving tourne dans `models`. Les Secrets Kubernetes étant scopés par namespace, il faut soit injecter les variables directement sur le `Deployment`, soit créer un Secret `s3-rustfs` dans `models` (voir `infra/kubernetes/manifests/rbac/s3-secret.yaml.template`, non versionné).

```bash
kubectl set env deployment/housing-sklearn -n models \
  S3_ENDPOINT="http://rustfs.mlops.svc:9000" \
  S3_BUCKET="mlflow" \
  S3_KEY="mlflow-artifacts/<experiment_id>/models/m-<model_id>/artifacts/model.skops" \
  AWS_ACCESS_KEY_ID="mlflow-access" \
  AWS_SECRET_ACCESS_KEY="<RUSTFS_SECRET_KEY>"

kubectl rollout status deployment/housing-sklearn -n models
kubectl logs -n models deployment/housing-sklearn --tail=50
```

Vérifier ensuite que le modèle est bien chargé depuis RustFS :
```bash
curl -s http://localhost:30080/v1/models/housing-sklearn
# Attendu :
# {"name":"housing-sklearn","ready":true,"source":"s3://mlflow/mlflow-artifacts/<exp_id>/models/m-<model_id>/artifacts/model.skops"}
```

Pour revenir au mode autonome en cas de maintenance RustFS :
```bash
kubectl set env deployment/housing-sklearn -n models S3_KEY=""
kubectl rollout status deployment/housing-sklearn -n models
```

### 6.5. Matrice des Versions ML (P3 vs P4) — Point de Vigilance Important

| Librairie / Runtime | P3 Entraînement (`ml/pyproject.toml`, `ml/uv.lock`, `versions.yaml`) | P4 Serving actuel (`serving/app/Dockerfile`, `requirements.txt`) | Statut |
| :--- | :--- | :--- | :--- |
| **Python** | `3.12.*` | `3.11-slim` | À aligner si nécessaire |
| **`skops`** | `0.16.0` | `0.16.0` | **Aligné** |
| **`joblib`** | `1.4.2` | `1.4.2` | **Aligné** |
| **`scikit-learn`** | `1.5.1` | `1.6.1` | **Écart mineur (à surveiller)** |
| **`numpy`** | `1.26.4` | `2.2.1` | **Écart majeur 1.x / 2.x (à surveiller)** |
| **`boto3`** | `1.43.116` | `1.35.90` | Compatible (API S3) |

> **Action recommandée lors du premier branchement d'un modèle `RandomForestRegressor` P3 :**
> Les objets internes `sklearn.tree._tree.Tree` sont sensibles aux changements d'ABI entre `scikit-learn 1.5.1` / `numpy 1.26.4` et `scikit-learn 1.6.1` / `numpy 2.2.1`. Si le chargement du `model.skops` champion lève une erreur de désérialisation ou produit un écart numérique non nul (`max_gap > 0`), il suffit d'aligner `serving/app/Dockerfile` (`python:3.12-slim`) et `serving/app/requirements.txt` (`scikit-learn==1.5.1`, `numpy==1.26.4`), puis de publier `localhost:30500/housing-sklearn:v2`.

### 6.6. Contrat de Données & Validation d'Équivalence Locale/Cluster (Jalon 5)

- **Features attendues (ordre strict issu de `ml/data/california_housing.manifest.json`) :**
  `[MedInc, HouseAge, AveRooms, AveBedrms, Population, AveOccup, Latitude, Longitude]` (8 `float`, cible `MedHouseVal`).
- **Note sur les logs scikit-learn :** Les scripts P3 entraînent les modèles sur un `DataFrame` pandas (colonnes nommées), tandis que `serving/app/main.py` passe un tableau `np.array(..., dtype=float)`. Scikit-learn peut donc afficher `UserWarning: X does not have valid feature names` dans les logs du pod : c'est bénin tant que l'ordre des 8 features est respecté.
- **Vérification du critère Jalon 5 (*« la prédiction obtenue est la même que celle calculée en local »*) :**
  ```bash
  # Comparer la prédiction locale du champion MLflow avec l'endpoint déployé (via tunnel SSH sur :30080)
  cd ml
  MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false uv run python -c '
  import json, urllib.request, pandas as pd, mlflow

  cols = ["MedInc","HouseAge","AveRooms","AveBedrms","Population","AveOccup","Latitude","Longitude"]
  sample = [[8.3252, 41.0, 6.9841, 1.0238, 322.0, 2.5556, 37.88, -122.23]]

  local_model = mlflow.sklearn.load_model("models:/california-housing@champion")
  local_pred = float(local_model.predict(pd.DataFrame(sample, columns=cols))[0])

  req = urllib.request.Request(
      "http://localhost:30080/v1/models/housing-sklearn:predict",
      data=json.dumps({"instances": sample}).encode(),
      headers={"Content-Type": "application/json"},
  )
  remote_pred = float(json.loads(urllib.request.urlopen(req).read())["predictions"][0])

  print(f"local={local_pred:.12f}  remote={remote_pred:.12f}  diff={abs(local_pred - remote_pred):.2e}")
  '
  ```

---

## 7. Validation & Tests de Bout en Bout (Pour P5 & Évaluation)

### 7.1. Accès via Ingress Traefik (`30080`) ou NodePort (`30081`)

- **Via Traefik Ingress (port `30080`, standard cluster) :** `http://<IP_NOEUD>:30080/v1/models/housing-sklearn:predict`
- **Via NodePort direct (port `30081`, bypass Ingress) :** `http://<IP_NOEUD>:30081/v1/models/housing-sklearn:predict`
- **Healthcheck / Readiness Kubernetes :** `GET /healthz` ou `GET /v1/models/housing-sklearn`

### 7.2. Commandes de Smoke-Test (`curl`)

Depuis un poste local avec tunnel SSH (`ssh -f -N -L 30080:10.10.0.93:30080 debian@192.168.200.130`) :

```bash
# 1. Vérification de l'état de santé et de la source du modèle
curl -s http://localhost:30080/v1/models/housing-sklearn
# Réponse validée (mode autonome) :
# {"name":"housing-sklearn","ready":true,"source":"builtin-california-housing-ridge"}

# 2. Requête d'inférence (8 features California Housing :
#    MedInc, HouseAge, AveRooms, AveBedrms, Population, AveOccup, Latitude, Longitude)
curl -s -X POST http://localhost:30080/v1/models/housing-sklearn:predict \
  -H "Content-Type: application/json" \
  -d '{"instances": [[8.3252, 41.0, 6.9841, 1.0238, 322.0, 2.5556, 37.88, -122.23]]}'
# Réponse validée :
# {"predictions":[4.131555620147316]}
```

---

## 8. Référence Historique : Validation Locale Initiale (Plan A — `kind`)

À titre de traçabilité, la procédure initiale de validation locale sous `kind` avec KServe `v0.14.0` en mode `RawDeployment` (avant constatation de la saturation CPU sur OpenStack) est conservée ci-dessous :

```bash
# Prérequis : cluster kind/k3d + cert-manager v1.16.2
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.16.2/cert-manager.yaml

# KServe v0.14.0 (Server-side apply pour éviter les limites de taille d'annotations)
kubectl apply --server-side --force-conflicts -f https://github.com/kserve/kserve/releases/download/v0.14.0/kserve.yaml
kubectl apply --server-side --force-conflicts -f https://github.com/kserve/kserve/releases/download/v0.14.0/kserve-cluster-resources.yaml

# Configuration en mode RawDeployment (sans Knative)
kubectl patch configmap inferenceservice-config -n kserve --type merge \
  -p '{"data": {"deploy": "{\"defaultDeploymentMode\": \"RawDeployment\"}"}}'

# Test témoin sklearn-iris (manifests archivés dans serving/)
kubectl apply -f serving/test-iris.yaml
kubectl port-forward svc/sklearn-iris-predictor 8080:80
curl -s -X POST http://localhost:8080/v1/models/sklearn-iris:predict \
  -H "Content-Type: application/json" \
  -d @serving/predict-iris.json
```

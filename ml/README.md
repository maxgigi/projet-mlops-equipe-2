# Pôle P3 — ML, données, MLflow

## Environnement Python (uv)

L'environnement est géré par [uv](https://docs.astral.sh/uv/) en mode projet :

- `pyproject.toml` : Python 3.12 et dépendances directes, versions figées
  (alignées sur le runtime sklearn de KServe v0.14.0) ;
- `uv.lock` : arbre complet figé (dépendances transitives et empreintes) ;
- `.python-version` : uv télécharge et utilise Python 3.12 automatiquement.

Depuis ce dossier (`ml/`) :

```bash
uv sync                               # crée ml/.venv, identique à uv.lock
uv run python src/prepare_data.py     # jeu de données figé (vérifie le SHA-256)
```

`uv run` exécute dans `.venv` sans avoir à l'activer. Pour changer une version :
modifier `pyproject.toml` (et, si besoin, la date `exclude-newer`), lancer
`uv lock`, puis reporter la version dans `versions.yaml`, le tout dans une PR.
`uv lock --check` vérifie que `uv.lock` est à jour.

## Tester MLflow avec Docker Compose

Depuis ce dossier (`ml/`), préparer la configuration puis démarrer la stack :

```bash
cp .env.example .env
docker compose -f compose.yaml up -d
docker compose -f compose.yaml ps
```

Ouvrir ensuite l’interface MLflow à l’adresse <http://localhost:5000>. Les
services PostgreSQL, RustFS et MLflow doivent être indiqués comme `healthy` ou
`running`. La console RustFS est disponible sur <http://localhost:9001> pour
vérifier le bucket `mlflow` et les artefacts.

Pour effectuer un test de bout en bout (run, métrique, modèle enregistré et
artefact) :

```bash
uv run python tests/smoke_test.py
```

Le test doit afficher un identifiant de run, une valeur RMSE et l’alias
`champion` du modèle `housing-smoke`. Les détails des services sont consultables
avec :

```bash
docker compose -f compose.yaml logs -f mlflow
```

À la fin du test :

```bash
docker compose -f compose.yaml down
```

## Entraînement

Depuis la racine du dépôt, lancez le script unifié :

```bash
python ml/src/training.py
```

Par défaut, le script combine les initialisations des deux scripts précédents :
les 12 combinaisons Random Forest (`n_estimators` = `50`, `100`, `150`, `200`;
`max_depth` = `10`, `20`, `None`), une Linear Regression et trois Ridge avec
StandardScaler (`alpha` = `0.1`, `1`, `10`) — 16 runs au total. Chaque modèle
est comparé au champion avant de mettre à jour l'alias `champion`.

Les scripts `init_random_forest.py` et `init_linear.py` exposent les fonctions
d'expérience que `training.py` orchestre.

Les modèles sont sérialisés au format `skops`. À la fin d'un lot d'entraînement,
le script compare le champion au fichier `.champion-version` à la racine du
dépôt. Si la version diffère, il copie le modèle vers
`s3://<MLFLOW_BUCKET>/serving/housing-model/v<champion-version>/model.skops`
(bucket `mlflow` par défaut), puis met à jour `.champion-version` avec la
version étiquetée du champion MLflow (par exemple `v3`). P4 peut lire ce fichier
depuis le dépôt pour construire la clé S3. Le script modifie le fichier
localement; committez cette modification pour la rendre disponible à P4 via Git.

Par défaut, le script accède à RustFS via `http://localhost:9000` et lit les
identifiants dans `ml/.env`. Définissez `RUSTFS_ENDPOINT_URL` si RustFS est
accessible à une autre adresse.

Pour n'entraîner qu'une configuration de modèle et régler ses hyperparamètres :

```bash
python ml/src/training.py --model random-forest --n-estimators 200 --max-depth 20
python ml/src/training.py --model linear
python ml/src/training.py --model ridge --alpha 0.1
```

Les paramètres `--test-size` et `--seed` sont partagés par les modèles.
Utilisez `python ml/src/training.py --help` pour la liste complète des options.
# Journal de Bord - NGUYEN Dinh  Huy (P3 MLflow)

## 21 octobre 2026

### Tâches :
- Lecture du cahier des charges et du planning
- Lecture les documents et instructions d'installation et utilisation de MLflow
- Réunion sur l'analyse de role de MLflow et de jeu des données California Housing dans le projet
- Configuration la machine host local pour installer MLflow

---

## 23 octobre 2026

### Tâches :
- Mise en place de l'environnement Python 3.12 (uv) avec des versions figées (ml/requirements.txt, ml/requirements.lock.txt) : scikit-learn 1.5.1, numpy 1.26.4 et joblib 1.4.2, alignés sur le runtime sklearn de KServe v0.14.0
- Gel du jeu de données California Housing : script ml/src/prepare_data.py et manifeste avec empreinte SHA-256 (le CSV, > 1000 Ko, est régénéré à l'identique et reste hors de Git)
- Lancement d'un serveur MLflow 3.17.2 local de développement

---

## 17 novembre 2026

### Tâches :
- Vérification  le MLflow sur local pour les premiers excutions 
- État des lieux du pôle P3 et plan de travail jusqu'au jalon J4 (27/11) , discussion  répartition avec Khanh (code ML pour Khanh, manifests Kubernetes pour moi)

---

## 18 novembre 2026

### Tâches :
- Passage de l'environnement Python à uv en mode projet (`ml/pyproject.toml`, `ml/uv.lock`, résolution figée au 23/10) ; job CI `uv lock --check`
- Smoke test réécrit pour MLflow 3 (jeu de données figé, vérification de l'alias `champion` et du rechargement)
- ADR-003 et ADR-004 révisés : PostgreSQL 16.15 et RustFS 1.0.6 (version stable) figés, plan B explicite
- Mesure mémoire de la pile P3 : 2,4 Go => 0,7 Go au repos (MLflow à 2 workers, jobs désactivés)

### Difficultés :
- Chargement du modèle bloqué hors du réseau Docker (URL présignées vers `rustfs:9000`) : résolu par `MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false`
- MLflow 3.17.2 enregistre les modèles sklearn en `model.skops`, non lu par le runtime sklearn de KServe : à trancher avec P4

---

## 19 novembre 2026

### Tâches:

- Continu de travailler sur les manifests Kubernetes

---

## 15 décembre 2026

### Tâches :
- Déploiement de la pile MLflow sur le cluster (namespace `mlops`) : PostgreSQL, RustFS, création du bucket et serveur MLflow
- Image MLflow poussée dans le registry du cluster (`10.10.0.93:30500`). MLflow est exposé sur le NodePort 30501, car le 30500 est déjà pris par ce registry
- Adaptation des manifests au cluster :
  - limites CPU de PostgreSQL et RustFS à 400m, pour que la pile tienne dans le quota de `mlops` (2 CPU) ;
  - stratégie `Recreate` pour MLflow, sinon une mise à jour dépasserait le quota ;
  - sondes plus tolérantes, à cause de la lenteur des VM (voir plus bas).
- Vérifications depuis mon poste, via un tunnel SSH :
  - smoke test complet : run, Model Registry, alias `champion`, rechargement du modèle depuis RustFS ;
  - persistance (K8S-3) : le pod PostgreSQL est supprimé puis recréé sur le même volume, et le modèle et l'alias sont toujours là.

### Difficultés :
- **Cluster inutilisable ~1 h après le redémarrage des VM** : l'apiserver redémarrait en boucle et `kubectl` ne répondait plus. Le cluster est revenu tout seul vers 08:10 UTC, sans intervention.
  - Cause : les VM tournent en émulation QEMU/TCG, pas avec KVM. La config Kolla contient `nova_compute_virt_type: "qemu"`.
  - Preuves : `systemd-detect-virt` renvoie `qemu`, et un calcul Python simple prend 17,6 s sur un worker contre 0,3 s sur un portable.
- **PostgreSQL tué par sa sonde liveness** pendant que MLflow créait son schéma : `pg_isready` mettait plus de 5 s à répondre, la création du schéma était annulée et repartait de zéro. Résolu avec une sonde plus tolérante (10 s de délai, 6 échecs avant redémarrage).
- Premier déploiement : ~35 min, contre 1 à 2 min sur kind.
- J'avais branché mon câble sur le port 7 du switch (VLAN 10) au lieu des ports 5 ou 6 (VLAN 20), d'où un « No route to host » vers le CP.

---

## 16 décembre 2026

### Tâches :
- Entraînement complet sur le MLflow du cluster, commencé le 15/12 au soir à la demande de Khanh : 16 configurations (12 Random Forest, 1 Linear Regression, 3 Ridge), toutes enregistrées dans le Model Registry (v1 à v16)
- Champion final : v16, `rf-n200-depthNone` (RMSE 0,504). Copié pour le serving dans `serving/housing-model/v16/model.skops` ; `.champion-version` committé pour P4
- J4 : cases ML cochées avec les preuves, sauf la note d'analyse (Khanh)
- README `ml/` et `platform/mlflow/` : tunnel RustFS et variables nécessaires pour entraîner sur le cluster

### Difficultés :
- **Envoi des gros Random Forest (~290 Mo) coupé à 120 s**, le délai HTTP par défaut du client MLflow. Le run échouait après ~30 min de tentatives. Résolu en relançant la configuration avec `MLFLOW_HTTP_REQUEST_TIMEOUT=900`.
- **Copie du champion vers `serving/` coupée à 60 s** (délai par défaut de boto3) : 5 tentatives échouées, alors que la copie prend 87 s pour 230 Mo. Copie refaite une fois avec un délai plus long.
- Même cause pour les deux : avec l'émulation TCG, tout est plus lent que les délais par défaut.

# Lab P5 - observabilité et tests

Ce dépôt automatise le laboratoire de mesure du pôle P5 : cluster k3s, application témoin, Prometheus/Grafana, alertes e-mail et scénarios de charge k6.

## 1. Prérequis

- Deux VM Ubuntu démarrées : `lab-k8s` (cluster) et `lab-load` (générateur de charge).
- Depuis l'hôte : accès réseau SSH aux deux VM et un utilisateur disposant de `sudo` sans mot de passe. L'accès par clé peut déjà être configuré ou être amorcé par le questionnaire interactif si l'authentification SSH par mot de passe est autorisée sur la VM.
- Pour produire les graphiques et le PDF depuis les résultats : Python 3 et `matplotlib` sur la machine qui exécute `bench/analyze.py`.
- Pour provisionner les règles d'alerte : `PyYAML` est installé automatiquement sur `lab-k8s` si nécessaire.

### Connexion SSH et clés

Par défaut, `lab-k8s` et `lab-load` utilisent le même utilisateur SSH (`SSH_USER`, par défaut `ubuntu`) et la même clé privée (`SSH_KEY`) : c'est le comportement historique. Il est possible de personnaliser séparément l'utilisateur et la clé de chaque machine :

```bash
SSH_USER=ubuntu                  # utilisateur commun par défaut
K8S_SSH_USER=                    # vide = SSH_USER
LOAD_SSH_USER=                   # vide = SSH_USER

SSH_KEY=~/.ssh/id_ed25519        # clé commune par défaut
K8S_SSH_KEY=                     # vide = SSH_KEY
LOAD_SSH_KEY=                    # vide = SSH_KEY
```

Par exemple, pour se connecter à `ubuntu@192.168.122.50` sur lab-k8s et `user@192.168.122.84` sur lab-load, définir `K8S_SSH_USER=ubuntu` et `LOAD_SSH_USER=user` (ou laisser `K8S_SSH_USER` vide si `SSH_USER=ubuntu`). Les champs utilisateur dédiés vides héritent de `SSH_USER`; les clés dédiées vides héritent de `SSH_KEY`. Dans le questionnaire, saisir `-` pour effacer une ancienne valeur dédiée et revenir à la valeur commune. Les anciennes configurations qui ne contiennent que `SSH_USER` restent compatibles.

Exemple avec des utilisateurs et des clés différents :

```bash
SSH_USER=ubuntu
K8S_SSH_USER=                 # lab-k8s utilise ubuntu
LOAD_SSH_USER=user            # lab-load utilise user
SSH_KEY=~/.ssh/id_ed25519
K8S_SSH_KEY=~/.ssh/p5-k8s
LOAD_SSH_KEY=~/.ssh/p5-load
```

À chaque lancement interactif d'`install.sh`, le script demande si les machines ont déjà un accès SSH par clé. Si la réponse est non, il propose de configurer l'accès automatiquement : l'utilisateur choisit 1 ou 2 machines, leur rôle et leur IP. Pour chaque VM, `ssh-copy-id` utilise le compte associé à son rôle (`K8S_SSH_USER` ou `LOAD_SSH_USER`, avec repli sur `SSH_USER`) et demande son mot de passe SSH ; seule la clé publique (`.pub`) est ajoutée dans le `~/.ssh/authorized_keys` de ce compte. La clé privée ne quitte jamais l'hôte et aucun mot de passe n'est enregistré. Il faut que l'authentification SSH par mot de passe soit temporairement autorisée sur la VM. Si la clé privée n'existe pas encore, le script propose de la créer avec `ssh-keygen`.

Le mode `./install.sh --defaults` reste entièrement non interactif : il suppose que les accès par clé sont déjà en place. `bench.sh` utilise automatiquement l’utilisateur et la clé effectifs de `lab-load` ; `install.sh` utilise l’utilisateur et la clé effectifs de chaque machine pour les vérifications, copies, installations et nettoyages. Les vérifications SSH sont non interactives (`BatchMode=yes`) : si une clé est protégée par une phrase de passe, ajoute-la à l'agent avec `ssh-add ~/.ssh/chemin_de_la_cle` avant de lancer les scripts. Lors de l'amorçage automatique, `install.sh` tente de charger la clé dans l'agent actif.

## 2. Installation

Toutes les commandes d'installation sont lancées depuis l'hôte, à la racine du dépôt.

```bash
# [HÔTE] Installation interactive
./install.sh

# [HÔTE] Valeurs mémorisées ou valeurs par défaut, sans question
./install.sh --defaults

# [HÔTE] Ne rejouer que l'application et le monitoring
./install.sh --only app,monitoring

# [HÔTE] Désinstaller le laboratoire des deux VM
./install.sh --clean
```

Pendant l'installation, la section « Alertes » propose par défaut :

- la création des règles Grafana et du point de contact `p5-email` ;
- le destinataire `alertes@p5.local` ;
- Mailpit comme serveur SMTP de test (aucun e-mail ne sort sur Internet).

L'interface Mailpit est accessible à `http://<IP de lab-k8s>:30825`. Elle permet de consulter les messages générés par Grafana.

### Utiliser une vraie adresse e-mail

Pour envoyer les alertes vers une boîte réelle, répondre `oui` à la question sur le serveur SMTP, puis renseigner le serveur `hôte:port`, l'utilisateur (éventuellement vide), l'adresse d'expédition et la politique TLS. Lors du premier passage au SMTP réel, l'adresse d'expédition proposée est le compte SMTP, ou le destinataire si aucun compte n'est nécessaire. Le mot de passe est saisi sans affichage. Pour effacer un ancien nom d'utilisateur mémorisé, saisir `-`.

Le mot de passe SMTP :

- n'est pas écrit dans `config.env` ;
- n'est pas passé en argument d'une commande ;
- transite par SSH dans un fichier temporaire protégé, puis est stocké dans le Secret Kubernetes `grafana-smtp` ;
- est retiré du fichier temporaire après création du Secret.

Pour une première installation avec SMTP réel, utiliser le mode interactif afin de saisir le mot de passe. Lors des installations suivantes, laisser le champ du mot de passe vide conserve le Secret déjà présent. Le mode `--defaults` ne demande jamais de mot de passe ; il convient donc à une installation SMTP déjà configurée ou à Mailpit.

Une adresse réelle avec Mailpit sélectionné ne recevra rien : Mailpit est un bac à sable local. Il faut sélectionner le serveur SMTP réel pour sortir vers Internet.

## 3. Dashboard d'accueil Grafana

L'installation provisionne automatiquement un second dashboard, **P5 - Kubernetes Overview**, dans le dossier **P5 - Observabilité**. Il reprend l'organisation de la vue Kubernetes Overview :

- six indicateurs : clusters, nœuds, namespaces, workloads, pods et conteneurs ;
- évolution de l'utilisation CPU et mémoire à l'échelle du cluster, avec seuils visuels à 60 % et 90 % ;
- tableau des dix images de conteneurs les plus présentes ;
- liste des alertes actives/pending remontées par Grafana Alerting.

Le filtre `Namespace` agit sur les workloads, les pods, les conteneurs et le tableau des images. Les indicateurs de cluster et les courbes de ressources restent globaux. Le dashboard se rafraîchit toutes les 30 secondes et affiche par défaut la dernière heure.

Le fichier source est `monitoring/dashboards/p5-kubernetes-overview.json`. Le script de monitoring le place dans un ConfigMap Kubernetes utilisé à la fois par le sidecar de dashboards et comme fichier monté dans le conteneur Grafana. `grafana.ini` définit `default_home_dashboard_path`, puis le script règle la préférence d'accueil de l'organisation et du compte administrateur sur l'UID `p5-k8s-overview`. Ainsi, il est affiché dès l'ouverture de Grafana et reste facile à retrouver dans le dossier **P5 - Observabilité**.

Le dashboard est éditable depuis Grafana (`allowUiUpdates: true`), mais son fichier JSON reste la source de référence à versionner. Les autres dashboards P5 sont provisionnés dans le même dossier **P5 - Observabilité** :

| Dashboard | Contenu principal |
|---|---|
| **Kubernetes Resources (CPU, mémoire, requests, limites, throttling)** | CPU et mémoire par conteneur, comparaison aux requests/limits, throttling CPU |
| **MLOps / Inference Monitoring (débit, erreurs HTTP, latence)** | RED de l'API d'inférence : RPS, taux d'erreur, p50/p95/p99, erreurs par endpoint |
| **Benchmark Monitoring (charge k6, VUs, débit, latence, erreurs)** | VUs, requêtes/s, latence et erreurs k6, requêtes vues côté serveur, CPU/mémoire des pods cibles |
| **Infrastructure Overview (CPU, mémoire, réplicas, latence)** | Ancien dashboard « P5 - Plateforme », renommé en conservant son UID et ses panneaux |

Le dashboard **P5 - Kubernetes Overview** reste la page d'accueil. Les autres dashboards sont facilement accessibles dans le dossier **P5 - Observabilité**. Les utilisateurs qui ont déjà défini une préférence personnelle d'accueil différente peuvent toujours la retrouver : une préférence personnelle Grafana est prioritaire sur la préférence de l'organisation.

Pour le déployer ou le mettre à jour :

```bash
# [HÔTE]
./install.sh --only monitoring
./install.sh --only verify
```

Les courbes CPU et mémoire utilisent les métriques `node_exporter`; les compteurs d'objets utilisent `kube-state-metrics`. Le dashboard MLOps utilise `http_requests_total` pour le débit et les erreurs. Son histogramme haute résolution `http_request_duration_highr_seconds_bucket` est agrégé au niveau du service car cette métrique ne porte pas le label `handler`. Si un panneau MLOps reste vide, vérifier dans Prometheus > Status > Targets que le ServiceMonitor `${APP_NAMESPACE}/${APP_NAME}` est UP, puis interroger `http_requests_total` et `http_request_duration_highr_seconds_bucket`.

### Métriques k6 en temps réel dans Prometheus

Le récepteur Prometheus Remote Write est activé par la valeur `prometheus.prometheusSpec.enableRemoteWriteReceiver` du chart kube-prometheus-stack. `lab-load` envoie, pendant chaque run k6, les séries `k6_*` vers `http://<IP lab-k8s>:<PROM_PORT>/api/v1/write`. Chaque répétition porte un `testid` unique (`B1-...-run1`, etc.) et les tags `bench_scenario` (B1/B2/B5) et `campaign`, ce qui permet de filtrer les campagnes dans **Benchmark Monitoring**. Les résultats `--summary-export` JSON, les CSV et les rapports restent inchangés.

La sortie k6 `experimental-prometheus-rw` est actuellement documentée comme expérimentale par Grafana k6. Elle est utilisée uniquement pour alimenter les graphes temps réel ; les fichiers JSON/CSV restent la référence durable des campagnes. Les benchmarks effectués avant l'activation de Remote Write ne sont pas rétro-importés dans Prometheus : leurs rapports restent consultables, mais ils n'apparaîtront pas dans les courbes k6 historiques de ce dashboard.

Le port Prometheus et son endpoint Remote Write sont exposés par le port-forward existant sur le réseau du laboratoire. Le récepteur Remote Write n'ajoute pas d'authentification : ne publie pas le port Prometheus sur Internet et limite son accès au réseau privé de lab. Le script `run_scenario.sh` vérifie que le récepteur est actif ; s'il ne l'est pas, le benchmark continue sans export live et affiche un avertissement.

## 4. Règles d'alerte Grafana

Les règles par défaut sont décrites dans `monitoring/alerting/alert-rules.yaml`. C'est le fichier à modifier pour ajouter, désactiver ou ajuster une alerte ; il n'est pas nécessaire de modifier le script Python générateur.

### Règles livrées par défaut

| Alerte | Condition initiale | Durée | Sévérité |
|---|---:|---:|---|
| CPU élevé | plus de 50 % de la limite CPU du pod | 2 min | warning |
| Mémoire proche de la limite | plus de 85 % de la limite mémoire | 5 min | warning |
| CPU bridé (throttling) | plus de 25 % des périodes CPU bridées | 5 min | warning |
| Aucun réplica disponible | moins de 1 réplica prêt | 1 min | critical |
| HPA au maximum | ratio réplicas courants / maximum supérieur à 99 % | 3 min | info |
| Pod redémarré | au moins un redémarrage sur 10 min | immédiat | warning |
| Latence p95 élevée | plus de 500 ms côté serveur | 3 min | warning |
| Erreurs HTTP 5xx | plus de 5 % des requêtes | 2 min | critical |

**Important pour le CPU :** le seuil de 50 % compare la consommation CPU totale des conteneurs d'un pod à la somme de leurs limites CPU déclarées dans Kubernetes. Il ne s'agit pas de 50 % de la capacité totale de la machine ou du cluster. Pour un pod à un seul conteneur limité à `1` CPU, le seuil est atteint à `0,5` cœur consommé.

### Modifier une règle

Chaque règle comprend les champs suivants :

- `title` : nom unique de l'alerte ;
- `expr` : requête PromQL ; les marqueurs `__NAMESPACE__` et `__APP__` sont remplacés à l'installation ;
- `operator` : `gt` (supérieur à) ou `lt` (inférieur à) ;
- `threshold` : seuil numérique ;
- `for` : durée pendant laquelle la condition doit rester vraie ;
- `severity` : `info`, `warning` ou `critical` ;
- `summary` : texte repris dans la notification ;
- `no_data` : comportement en l'absence de données (`OK`, `NoData` ou `Alerting`) ;
- `enabled` : `false` pour désactiver la règle sans la supprimer.

Exemple de règle (à ajouter sous `rules:`) :

```yaml
  - title: "CPU très élevé (plus de 80 % de la limite)"
    expr: >-
      sum(rate(container_cpu_usage_seconds_total{namespace="__NAMESPACE__",container!=""}[2m])) by (pod)
      / sum(kube_pod_container_resource_limits{namespace="__NAMESPACE__",resource="cpu",container!=""}) by (pod)
    operator: gt
    threshold: 0.8
    for: 3m
    severity: critical
    summary: "Un pod de __NAMESPACE__ dépasse 80 % de sa limite CPU."
    enabled: true
```

Pour désactiver une alerte déjà provisionnée, passer `enabled: false` puis lancer une fois `./install.sh --only monitoring` : le générateur fournit à Grafana son UID dans `deleteRules`, et Grafana supprime cette règle. Tu peux ensuite retirer le bloc du fichier. Si tu supprimes directement un bloc actif sans cette étape, son ancien UID n'est plus connu par le générateur.

Les doubles accolades `{{` et `}}` sont interdites dans ce fichier, car Helm les interprète comme des gabarits ; les accolades simples des filtres PromQL restent normales.

Après toute modification, relancer depuis l'hôte :

```bash
# [HÔTE]
./install.sh --only monitoring
```

Le script reconstruit les fichiers de provisioning, met à jour la release Helm et redémarre Grafana lorsque les règles ou le contact point ont changé. Les alertes provisionnées sont gérées par le fichier : modifier une règle depuis l'interface Grafana n'est pas la méthode persistante ; effectuer les changements dans `alert-rules.yaml`.

### Point de contact et routage

Le générateur `monitoring/alerting/build_alerting.py` crée :

- le point de contact e-mail Grafana `p5-email` ;
- la liste des destinataires configurés pendant l'installation ;
- une politique de notification qui route les alertes vers ce point de contact.

Le choix « alertes : non » pendant l'installation supprime aussi les règles P5 et le point de contact `p5-email`, puis réinitialise la politique de notification de l'organisation Grafana. Attention : Grafana considère l'arbre des politiques comme une ressource unique ; ce provisioning remplace l'arbre complet. Ce comportement convient à la pile dédiée du laboratoire, mais il faut adapter le générateur avant de l'utiliser sur une instance Grafana partagée.

La source Prometheus utilisée par les règles est identifiée par `PROM_DATASOURCE_UID` (par défaut `prometheus`). Si tu as modifié l'UID de la datasource dans Grafana, renseigne la même valeur lors de l'installation.

## 5. Lancer les benchmarks et récupérer les résultats

Depuis l'hôte :

```bash
# [HÔTE]
./bench.sh
```

Les scénarios disponibles sont B1 (référence), B2 (paliers de charge/saturation) et B5 (autoscaling). Le protocole commun demande au moins trois répétitions par scénario. Les résultats sont enregistrés sur `lab-load`, analysés, puis peuvent être rapatriés sur l'hôte.

Pour analyser un dossier déjà présent sur l'hôte sans relancer de charge :

```bash
# [HÔTE] Exemple avec une campagne déjà rapatriée
python3 bench/analyze.py --results resultat_bench/test1 --prometheus none
```

L'analyseur lit en priorité les JSON k6. S'ils ne sont plus présents, il recharge les répétitions à partir de `runs.csv`. Les anciennes versions de `runs.csv` restent acceptées, même sans les colonnes de métadonnées Prometheus ; dans ce cas, les tableaux et graphiques de synthèse sont générés, mais pas les timelines Prometheus.

## 6. Comprendre les CSV et les rapports

L'analyseur écrit quatre types de livrables dans le dossier des résultats :

| Fichier | Granularité | Ce qu'il contient | À quoi il sert |
|---|---|---|---|
| `runs.csv` | Une ligne par répétition ; pour B2, une ligne supplémentaire par palier | p50, p95, p99, maximum, débit, taux d'erreur, nombre de requêtes et métadonnées du run | Traçabilité des mesures ; réanalyse ; source de repli quand les JSON ne sont plus disponibles |
| `summary.csv` | Une ligne par campagne, scénario, partie et indicateur | nombre de runs, médiane, minimum, maximum, écart-type | Comparer les campagnes et copier les statistiques dans le rapport final |
| `rapport-bench.pdf` | Rapport prêt à lire | synthèse, avertissements, tableaux et graphiques | Lecture et partage sans ouvrir les CSV |
| `rapport-bench.md` | Rapport texte | mêmes résultats en Markdown | Intégration dans le README ou le rapport de projet |

Les deux CSV sont complémentaires et doivent être conservés ensemble. `runs.csv` garde le détail de chaque répétition ; `summary.csv` facilite la comparaison statistique. Les tableaux du rapport affichent `médiane (minimum–maximum)` ; l'écart-type reste dans `summary.csv`.

Les graphiques produits incluent les percentiles de latence, les courbes de saturation B2 et, si les métadonnées de début/fin et Prometheus sont disponibles, des timelines de débit, réplicas, latence p95 et CPU.

## 7. Vérification et nettoyage

```bash
# [HÔTE] Vérification de l'installation : incluse dans install.sh (étape verify)
./install.sh --only verify

# [LAB-K8S] Consulter les pods
kubectl get pods -A

# [LAB-K8S] Vérifier les règles et le point de contact via l'API Grafana
kubectl -n <MONITORING_NAMESPACE> get pods
```

Remplace `<MONITORING_NAMESPACE>` par la valeur choisie pendant l’installation (par défaut `monitoring`).

Pour détruire le laboratoire, utiliser `./install.sh --clean` depuis l'hôte. Cette commande retire les composants installés par le projet sur les deux VM ; elle ne supprime pas le dépôt local.

## 8. Organisation du dépôt

| Fichier | Rôle | Machine |
|---|---|---|
| `install.sh` | Questions, configuration, envoi des fichiers et orchestration | Hôte |
| `lib/common.sh` | Fonctions partagées | Hôte et VM |
| `scripts/10_base_k8s.sh` | k3s, Helm, Docker et métriques de base | lab-k8s |
| `scripts/20_deploy_app.sh` | Application témoin et manifests | lab-k8s |
| `scripts/30_monitoring.sh` | Prometheus, Grafana, Mailpit, alertes et contact point | lab-k8s |
| `scripts/40_load_generator.sh` | Installation de k6 et préparation des scénarios | lab-load |
| `scripts/50_verify.sh` | Vérification de la chaîne et des alertes | lab-k8s |
| `scripts/99_cleanup.sh` | Nettoyage des composants installés | lab-k8s et lab-load |
| `bench/run_scenario.sh`, `bench/k6/load.js` | Scénarios de charge B1/B2/B5 | lab-load |
| `bench/analyze.py` | Analyse JSON/CSV, agrégation, graphiques et rapports | Hôte ou lab-load |
| `monitoring/alerting/alert-rules.yaml` | Catalogue modifiable des règles | Hôte |
| `monitoring/dashboards/*.json` | Kubernetes Overview, Kubernetes Resources, MLOps / Inference, Benchmark Monitoring et Infrastructure Overview | Hôte |
| `monitoring/alerting/build_alerting.py` | Conversion YAML simplifié vers Grafana | lab-k8s |

`config.env` et `bench.env` sont des fichiers locaux générés par les scripts ; ils ne doivent pas être versionnés. Le mot de passe Grafana est conservé dans le Secret Kubernetes `grafana-admin`, pas dans le dépôt.

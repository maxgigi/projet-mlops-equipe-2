# Journal de bord – 21/10/2026 (Bloc 1)

**Objectif de la séance :** vérifier la faisabilité technique du Serving de modèles de Machine Learning dans un environnement Kubernetes.

Nous avons commencé par créer un cluster Kubernetes local avec kind sur Debian. Pour pouvoir héberger et interroger des modèles, nous avons installé cert-manager (v1.16.2), puis KServe (v0.14.0), en privilégiant une configuration simple basée sur `RawDeployment`.

Une difficulté est apparue lors de l'installation des ressources Kubernetes personnalisées (CRD). Le passage à une application côté serveur avec les options `--server-side --force-conflicts` a permis de résoudre ce problème.

Pour vérifier notre installation, nous avons utilisé un modèle de classification Iris basé sur scikit-learn. L'envoi d'une requête d'inférence a retourné deux prédictions de classe 1, ce qui confirme le fonctionnement de notre environnement de test.

**Suite du travail :** formaliser nos décisions techniques et étudier avec P3 les modalités de récupération des modèles depuis le système de stockage.

---

# Journal de bord – 17/11/2026 (Bloc 2 – Jalon J1)

Cette séance était principalement consacrée à la réflexion architecturale et à la préparation du premier jalon du projet.

**Étude des solutions techniques**

Nous avons étudié plusieurs façons de mettre à disposition les modèles entraînés. Compte tenu des limitations de notre infrastructure OpenStack, nous avons privilégié le mode `RawDeployment` de KServe. Cette solution permet de limiter la complexité du déploiement par rapport à une architecture reposant sur Knative. FastAPI a également été étudié comme solution alternative. Les arguments de cette décision ont été consignés dans l'ADR-008.

**Intégration avec les autres parties du projet**

Nous avons défini la manière dont le Serving devra interagir avec les modèles enregistrés dans MLflow et stockés sur RustFS. Nous avons également précisé les contraintes de compatibilité avec scikit-learn 1.5.1 ainsi que le protocole utilisé pour les requêtes d'inférence.

**Préparation des éléments techniques**

Le répertoire `serving/` a été organisé pour permettre aux autres membres du groupe de reproduire facilement notre installation. Il regroupe les configurations Kubernetes, les données utilisées pour tester les modèles et les instructions de mise en service.

**Bilan de la séance**

Nous avons revu notre documentation à partir des remarques du tuteur et vérifié que les décisions présentes sur Git correspondaient bien à l'architecture proposée. Ce travail nous permet de mieux préparer la présentation du 20 novembre et d'anticiper les difficultés

## Journal de bord – 15/12/2026 (P4 — Serving)

- **Basculement vers le plan B :** Face aux difficultés rencontrées lors de la mise en œuvre de KServe sur l'environnement collectif, abandon du plan A au profit d'une solution de Serving basée sur FastAPI, conformément à l'alternative prévue dans l'ADR-008.
- **Développement du service d'inférence :** Mise en place d'une API REST permettant de charger les modèles entraînés et de retourner les prédictions au format JSON, tout en conservant la structure des endpoints du protocole V1.
- **Communication avec RustFS :** Implémentation de la récupération des modèles via Boto3 et prise en charge des formats Joblib et Skops.
- **Conteneurisation :** Création d'une image Docker intégrant l'application FastAPI et ses dépendances afin de faciliter son déploiement.
- **Difficultés rencontrées :** L'accès au contrôleur est limité à un seul ordinateur connecté physiquement par câble Ethernet. Cette contrainte complique le travail en parallèle, la coordination entre les membres de l'équipe et la réalisation des manipulations sur l'environnement collectif.
- **Bilan :** Finalisation de l'implémentation du plan B, permettant de poursuivre la mission de Serving malgré les difficultés rencontrées avec la solution initiale.

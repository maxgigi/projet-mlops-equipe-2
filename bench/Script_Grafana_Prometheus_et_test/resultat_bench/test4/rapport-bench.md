# Rapport de benchmark

Généré le 15/12/2026 à 17:05.

## À quoi servent les fichiers CSV ?

- **runs.csv** : une ligne par répétition (et par palier pour B2). Il conserve les mesures détaillées et sert de source de repli pour régénérer ce rapport sans les JSON k6.
- **summary.csv** : une ligne par campagne, partie et indicateur ; il regroupe le nombre de répétitions, la médiane, le minimum, le maximum et l'écart-type. Il sert à comparer rapidement les campagnes.
- Les cellules du tableau ci-dessous affichent la médiane (min–max). L'écart-type reste disponible dans summary.csv.

## Campagnes analysées

- B5 · 15/12/2026 16:26 · « envraiontest » · 2 répétition(s)
- B5 · 15/12/2026 16:42 · « testavcsup » · 3 répétition(s)

## Avertissements

- B5 (15/12/2026 16:26) : moins de 3 répétitions (exigence du protocole §9).

## Résultats

| Scénario | Campagne | Partie | Runs | p50 (ms) | p95 (ms) | p99 (ms) | Débit (req/s) | Erreurs (%) |
|---|---|---|---|---|---|---|---|---|
| B5 | 15/12/2026 16:26 (envraiontest) | global | 2 | 40.4 (31.1–49.7) | 240.2 (183.1–297.3) | 405.3 (294.1–516.4) | 617.9 (566.4–669.3) | 0.0 (0.0–0.0) |
| B5 | 15/12/2026 16:42 (testavcsup) | global | 3 | 48.6 (47.6–51.5) | 179.9 (176.9–180.4) | 285.0 (281.4–293.3) | 660.0 (658.0–664.1) | 0.0 (0.0–0.0) |

Cellules : médiane (min–max) sur les répétitions.

## Graphiques

![B5-percentiles](B5-percentiles.png)
![B5-timeline-20261215-164208](B5-timeline-20261215-164208.png)

## Comment lire ce rapport

- **p50 (médiane)** : La moitié des requêtes répondent plus vite que cette valeur : le temps typique.
- **p95** : 95 % des requêtes répondent plus vite ; seules les 5 % les plus lentes dépassent.
- **p99** : 99 % répondent plus vite ; mesure la « queue » de latence, sensible aux cas isolés.
- **Médiane (min–max)** : Chaque cellule donne la médiane sur les répétitions, puis l'écart entre le meilleur et le pire run : un écart large signale une mesure bruitée.
- **Débit** : Requêtes traitées par seconde (par palier pour B2).
- **Saturation** : Palier à partir duquel ajouter des clients ne fait plus croître le débit de plus de 10 %.
- **Latence client / serveur** : k6 mesure côté client (réseau compris, valeur exacte) ; Prometheus mesure côté serveur (valeur estimée par paliers d'histogramme).

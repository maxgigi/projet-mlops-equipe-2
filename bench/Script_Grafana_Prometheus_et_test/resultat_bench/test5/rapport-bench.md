# Rapport de benchmark

Généré le 15/12/2026 à 17:45.

## À quoi servent les fichiers CSV ?

- **runs.csv** : une ligne par répétition (et par palier pour B2). Il conserve les mesures détaillées et sert de source de repli pour régénérer ce rapport sans les JSON k6.
- **summary.csv** : une ligne par campagne, partie et indicateur ; il regroupe le nombre de répétitions, la médiane, le minimum, le maximum et l'écart-type. Il sert à comparer rapidement les campagnes.
- Les cellules du tableau ci-dessous affichent la médiane (min–max). L'écart-type reste disponible dans summary.csv.

## Campagnes analysées

- B2 · 15/12/2026 17:13 · « testavcsup » · 3 répétition(s)

## Points clés

- [B2 15/12/2026 17:13 (testavcsup)] débit maximal : 658.2 req/s ; le débit plafonne dès 25 clients.

## Résultats

| Scénario | Campagne | Partie | Runs | p50 (ms) | p95 (ms) | p99 (ms) | Débit (req/s) | Erreurs (%) |
|---|---|---|---|---|---|---|---|---|
| B2 | 15/12/2026 17:13 (testavcsup) | global | 3 | 23.2 (19.7–25.1) | 116.3 (106.2–121.4) | 226.6 (203.7–242.8) | 486.1 (480.1–538.7) | 0.0 (0.0–0.0) |
| B2 | 15/12/2026 17:13 (testavcsup) | palier_1 | 3 | 6.8 (6.2–11.5) | 13.1 (13.0–13.5) | 15.9 (15.6–16.1) | 113.3 (108.6–115.3) | 0.0 (0.0–0.0) |
| B2 | 15/12/2026 17:13 (testavcsup) | palier_5 | 3 | 5.5 (5.2–8.9) | 31.9 (15.5–34.4) | 64.1 (28.5–75.2) | 421.3 (410.1–615.7) | 0.0 (0.0–0.0) |
| B2 | 15/12/2026 17:13 (testavcsup) | palier_10 | 3 | 12.4 (11.3–12.7) | 47.8 (44.0–47.9) | 69.5 (69.1–80.4) | 590.0 (588.4–605.5) | 0.0 (0.0–0.0) |
| B2 | 15/12/2026 17:13 (testavcsup) | palier_25 | 3 | 28.3 (26.8–29.9) | 99.5 (90.8–100.7) | 155.1 (147.8–172.8) | 658.2 (646.8–675.6) | 0.0 (0.0–0.0) |
| B2 | 15/12/2026 17:13 (testavcsup) | palier_50 | 3 | 55.2 (51.8–56.5) | 207.8 (181.0–219.7) | 308.0 (273.7–347.2) | 647.9 (647.1–681.9) | 0.0 (0.0–0.0) |

Cellules : médiane (min–max) sur les répétitions.

## Graphiques

![B2-paliers](B2-paliers.png)
![B2-timeline-20261215-171303](B2-timeline-20261215-171303.png)

## Comment lire ce rapport

- **p50 (médiane)** : La moitié des requêtes répondent plus vite que cette valeur : le temps typique.
- **p95** : 95 % des requêtes répondent plus vite ; seules les 5 % les plus lentes dépassent.
- **p99** : 99 % répondent plus vite ; mesure la « queue » de latence, sensible aux cas isolés.
- **Médiane (min–max)** : Chaque cellule donne la médiane sur les répétitions, puis l'écart entre le meilleur et le pire run : un écart large signale une mesure bruitée.
- **Débit** : Requêtes traitées par seconde (par palier pour B2).
- **Saturation** : Palier à partir duquel ajouter des clients ne fait plus croître le débit de plus de 10 %.
- **Latence client / serveur** : k6 mesure côté client (réseau compris, valeur exacte) ; Prometheus mesure côté serveur (valeur estimée par paliers d'histogramme).

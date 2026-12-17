# Rapport de benchmark

Généré le 14/12/2026 à 10:26.

## À quoi servent les fichiers CSV ?

- **runs.csv** : une ligne par répétition (et par palier pour B2). Il conserve les mesures détaillées et sert de source de repli pour régénérer ce rapport sans les JSON k6.
- **summary.csv** : une ligne par campagne, partie et indicateur ; il regroupe le nombre de répétitions, la médiane, le minimum, le maximum et l'écart-type. Il sert à comparer rapidement les campagnes.
- Les cellules du tableau ci-dessous affichent la médiane (min–max). L'écart-type reste disponible dans summary.csv.

## Campagnes analysées

- B2 · 14/12/2026 09:45 · 1 répétition(s)
- B2 · 14/12/2026 09:54 · « testavcsup » · 3 répétition(s)

## Points clés

- [B2 14/12/2026 09:45] débit maximal : 402.0 req/s ; le débit plafonne dès 5 clients.
- [B2 14/12/2026 09:54 (testavcsup)] débit maximal : 706.8 req/s ; le débit plafonne dès 25 clients.

## Avertissements

- B2 (14/12/2026 09:45) : moins de 3 répétitions (exigence du protocole §9).

## Résultats

| Scénario | Campagne | Partie | Runs | p50 (ms) | p95 (ms) | p99 (ms) | Débit (req/s) | Erreurs (%) |
|---|---|---|---|---|---|---|---|---|
| B2 | 14/12/2026 09:45 | global | 1 | 10.4 (10.4–10.4) | 34.5 (34.5–34.5) | 61.5 (61.5–61.5) | 303.5 (303.5–303.5) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:45 | palier_1 | 1 | 6.3 (6.3–6.3) | 13.8 (13.8–13.8) | 16.2 (16.2–16.2) | 113.5 (113.5–113.5) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:45 | palier_5 | 1 | 9.5 (9.5–9.5) | 29.2 (29.2–29.2) | 54.1 (54.1–54.1) | 402.0 (402.0–402.0) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:45 | palier_10 | 1 | 13.9 (13.9–13.9) | 47.0 (47.0–47.0) | 74.4 (74.4–74.4) | 213.4 (213.4–213.4) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:45 | palier_25 | 1 | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:45 | palier_50 | 1 | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | global | 3 | 27.4 (20.2–30.0) | 101.1 (99.2–120.0) | 233.4 (192.4–240.2) | 482.8 (452.0–538.5) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | palier_1 | 3 | 6.1 (6.1–7.0) | 13.6 (13.4–14.0) | 16.2 (15.9–16.3) | 114.4 (110.1–114.6) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | palier_5 | 3 | 13.1 (5.7–13.5) | 65.7 (18.0–69.5) | 93.5 (32.6–98.9) | 210.1 (199.3–578.2) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | palier_10 | 3 | 11.3 (10.8–11.8) | 39.5 (38.2–45.4) | 62.0 (58.1–83.5) | 613.9 (605.2–655.5) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | palier_25 | 3 | 31.0 (28.7–31.4) | 91.7 (79.6–102.3) | 155.5 (148.8–163.9) | 679.5 (653.3–705.9) | 0.0 (0.0–0.0) |
| B2 | 14/12/2026 09:54 (testavcsup) | palier_50 | 3 | 55.1 (51.4–56.9) | 200.5 (160.7–202.6) | 325.9 (248.7–346.5) | 706.8 (677.0–743.6) | 0.0 (0.0–0.0) |

Cellules : médiane (min–max) sur les répétitions.

## Graphiques

![B2-paliers](B2-paliers.png)
![B2-timeline-20261214-095413](B2-timeline-20261214-095413.png)

## Comment lire ce rapport

- **p50 (médiane)** : La moitié des requêtes répondent plus vite que cette valeur : le temps typique.
- **p95** : 95 % des requêtes répondent plus vite ; seules les 5 % les plus lentes dépassent.
- **p99** : 99 % répondent plus vite ; mesure la « queue » de latence, sensible aux cas isolés.
- **Médiane (min–max)** : Chaque cellule donne la médiane sur les répétitions, puis l'écart entre le meilleur et le pire run : un écart large signale une mesure bruitée.
- **Débit** : Requêtes traitées par seconde (par palier pour B2).
- **Saturation** : Palier à partir duquel ajouter des clients ne fait plus croître le débit de plus de 10 %.
- **Latence client / serveur** : k6 mesure côté client (réseau compris, valeur exacte) ; Prometheus mesure côté serveur (valeur estimée par paliers d'histogramme).

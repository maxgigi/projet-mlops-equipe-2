#!/usr/bin/env python3
"""Agrège les résultats k6, produit le tableau de synthèse (§9) et les graphiques.

Entrée : les fichiers JSON écrits par ``run_scenario.sh`` (``k6 --summary-export``),
nommés ``B1-20261120-153000-run1.json``, et leurs fichiers ``*.meta.json`` (heure
de début et de fin de chaque répétition, étiquette de la campagne).

Tableau : pour chaque campagne, la **médiane** et la dispersion (min–max) sur les
répétitions, comme l'exige le protocole.

Graphiques (PNG) :
  - B1, B5 (vue d'ensemble) : percentiles p50/p95/p99, médiane et min–max des runs ;
  - B2 : **courbe de saturation**, latence et débit selon le nombre de clients, avec
    repérage du palier où le débit cesse de croître. Si plusieurs campagnes B2
    existent, elles sont superposées (comparer par exemple deux limites CPU) ;
  - **timelines** (B2, B5) : débit, réplicas, latence p95 et CPU dans le temps, avec les
    répétitions superposées. Elles interrogent Prometheus sur la durée de chaque run.

Sorties dans le dossier des résultats :
  - runs.csv     : UNE LIGNE PAR RÉPÉTITION (et par palier pour B2). Données brutes, trace
                   vérifiable d'où viennent les médianes ; s'ouvre dans un tableur ;
  - summary.csv  : UNE LIGNE PAR CAMPAGNE ET INDICATEUR (médiane, min, max, écart-type),
                   calculée depuis runs.csv ;
  - rapport-bench.pdf : rapport lisible (synthèse, tableaux, graphiques, légende) ;
  - rapport-bench.md  : même contenu en Markdown (à coller dans un README ou le rapport) ;
  - les graphiques PNG.

Usage :
  python3 analyze.py                          # lit ./results, graphiques inclus
  python3 analyze.py --results ~/p5/bench/results --no-plot
  python3 analyze.py --prometheus none        # sans timelines (Prometheus injoignable)

Seule la bibliothèque standard est nécessaire ; matplotlib sert aux graphiques.
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import re
import statistics
import sys
import textwrap
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from datetime import datetime
from pathlib import Path

# Nom attendu des fichiers : <scénario>-<AAAAMMJJ-HHMMSS>-run<n>.json
FILE_RE = re.compile(
    r"^(?P<scenario>B\d+)-(?P<stamp>\d{8}-\d{6})-run(?P<run>\d+)\.json$"
)

PALIER_SECONDS = 120       # durée d'un palier de B2 (débit par palier = nombre / durée)
MIN_REPETITIONS = 3        # exigence du protocole commun (§9)
SATURATION_GAIN = 1.10     # débit qui progresse de moins de 10 % = saturation

# Repères temporels des scénarios : DOIVENT refléter bench/k6/load.js.
# (secondes depuis le début du run, libellé affiché sur la timeline)
STAGES = {
    "B2": [(0, "1 client"), (120, "5"), (240, "10"), (360, "25"), (480, "50")],
    "B5": [(0, "montée"), (60, "plateau 50 clients"), (360, "descente"), (420, "repos")],
}

# Timelines : fenêtre de requête Prometheus autour de chaque run.
TIMELINE_MIN_SECONDS = 90  # en dessous, la timeline n'apporte rien (B1)
PRE_ROLL, POST_ROLL = 30, 90
PROM_STEP = 10             # pas de la requête (s) ; la collecte se fait toutes les 15 s

INDICATORS = [
    ("p50_ms", "p50 (ms)"),
    ("p95_ms", "p95 (ms)"),
    ("p99_ms", "p99 (ms)"),
    ("throughput_rps", "Débit (req/s)"),
    ("error_pct", "Erreurs (%)"),
]


# --------------------------------------------------------------------------- #
# Lecture des fichiers k6
# --------------------------------------------------------------------------- #
def _num(d: dict | None, *keys: str) -> float | None:
    """Retourne la première valeur numérique trouvée sous l'une des clés."""
    if not isinstance(d, dict):
        return None
    for key in keys:
        if d.get(key) is not None:
            return float(d[key])
    return None


def extract(metrics: dict, suffix: str = "", seconds: float | None = None):
    """Extrait les indicateurs d'un jeu de métriques k6.

    ``suffix`` vaut "" pour les métriques globales, ou par exemple
    "{scenario:palier_5}" pour la sous-métrique d'un palier de B2.
    ``seconds`` : durée sur laquelle calculer le débit (None = « rate » de k6).
    """
    duration = metrics.get("http_req_duration" + suffix)
    requests = metrics.get("http_reqs" + suffix)
    failed = metrics.get("http_req_failed" + suffix)
    if duration is None or requests is None:
        return None

    count = _num(requests, "count")
    throughput = count / seconds if (seconds and count is not None) else _num(requests, "rate")

    # Taux d'erreur : champ « value » (ou « rate »), sinon calculé depuis
    # passes (requêtes en échec) et fails (requêtes réussies).
    error_ratio = _num(failed, "value", "rate")
    if error_ratio is None and isinstance(failed, dict):
        passes, fails = failed.get("passes"), failed.get("fails")
        if passes is not None and fails is not None and (passes + fails) > 0:
            error_ratio = passes / (passes + fails)

    return {
        "p50_ms": _num(duration, "med", "p(50)"),
        "p95_ms": _num(duration, "p(95)"),
        "p99_ms": _num(duration, "p(99)"),
        "max_ms": _num(duration, "max"),
        "throughput_rps": throughput,
        "error_pct": None if error_ratio is None else error_ratio * 100,
        "requests": count,
    }


def read_meta(result_path: Path) -> dict:
    """Lit le fichier .meta.json associé à un résultat (vide s'il n'existe pas)."""
    meta_path = result_path.with_name(result_path.name[: -len(".json")] + ".meta.json")
    if not meta_path.exists():
        return {}
    try:
        return json.loads(meta_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError:
        return {}


def _csv_number(value: str | None) -> float | None:
    """Convertit une cellule CSV numérique ; une cellule vide devient None."""
    if value is None or value.strip() == "":
        return None
    try:
        number = float(value)
    except ValueError:
        return None
    return number if math.isfinite(number) else None


def load_runs_csv(path: Path) -> list[dict]:
    """Recharge les répétitions depuis runs.csv lorsque les JSON k6 ne sont plus là.

    Les anciennes versions du CSV (sans métadonnées Prometheus) restent acceptées.
    Les timelines ne sont disponibles que si start_epoch/end_epoch/prom_url/namespace
    ont été enregistrés ; les tableaux et graphiques de synthèse restent possibles.
    """
    rows: list[dict] = []
    numeric_fields = ("p50_ms", "p95_ms", "p99_ms", "max_ms", "throughput_rps",
                      "error_pct", "requests", "start_epoch", "end_epoch")
    with path.open(newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        required = {"scenario", "stamp", "run", "part", "p50_ms", "p95_ms",
                    "p99_ms", "throughput_rps", "error_pct"}
        missing = required - set(reader.fieldnames or [])
        if missing:
            raise ValueError(f"{path.name} : colonnes manquantes : {', '.join(sorted(missing))}")
        for line_no, raw in enumerate(reader, start=2):
            try:
                row = {
                    "scenario": (raw.get("scenario") or "").strip(),
                    "stamp": (raw.get("stamp") or "").strip(),
                    "label": (raw.get("label") or "").strip(),
                    "run": int(raw.get("run") or 0),
                    "part": (raw.get("part") or "global").strip(),
                    "prom_url": (raw.get("prom_url") or "").strip(),
                    "namespace": (raw.get("namespace") or "").strip(),
                }
                row.update({name: _csv_number(raw.get(name)) for name in numeric_fields})
                if (not row["scenario"] or not row["stamp"] or row["run"] < 1
                        or not row["part"]):
                    raise ValueError("identifiant scénario/campagne/run/partie incomplet")
                rows.append(row)
            except (TypeError, ValueError) as err:
                print(f"[ATTENTION] {path.name}, ligne {line_no} : {err}, ignorée.",
                      file=sys.stderr)
    return rows


def load_runs(results_dir: Path) -> list[dict]:
    """Charge les runs depuis les JSON k6, ou depuis runs.csv en leur absence.

    Une ligne = une répétition d'une « partie » : "global" pour tout le test,
    ou "palier_<n>" pour chaque palier de B2. Les JSON sont prioritaires car ils
    permettent aussi de reconstruire les métadonnées de chronologie.
    """
    json_paths = [p for p in sorted(results_dir.glob("*.json")) if FILE_RE.match(p.name)]
    if not json_paths:
        csv_path = results_dir / "runs.csv"
        if csv_path.is_file():
            print(f"Aucun JSON k6 trouvé : lecture de {csv_path.name}.")
            try:
                return load_runs_csv(csv_path)
            except (OSError, ValueError) as err:
                print(f"[ERREUR] Impossible de lire {csv_path} : {err}", file=sys.stderr)
                return []
        return []

    rows: list[dict] = []
    for path in json_paths:
        match = FILE_RE.match(path.name)
        try:
            metrics = json.loads(path.read_text(encoding="utf-8"))["metrics"]
        except (json.JSONDecodeError, KeyError, TypeError) as err:
            print(f"[ATTENTION] {path.name} illisible ({err}), ignoré.", file=sys.stderr)
            continue

        meta = read_meta(path)
        base = {
            "scenario": match["scenario"],
            "stamp": match["stamp"],
            "run": int(match["run"]),
            "label": meta.get("label", ""),
            "start_epoch": meta.get("start_epoch"),
            "end_epoch": meta.get("end_epoch"),
            "prom_url": meta.get("prom_url", ""),
            "namespace": meta.get("namespace", ""),
        }

        values = extract(metrics)
        if values:
            rows.append({**base, "part": "global", **values})

        # Sous-métriques de B2 : une par palier (voir load.js, section thresholds)
        for key in metrics:
            sub = re.fullmatch(r"http_req_duration\{scenario:(palier_\d+)\}", key)
            if sub:
                part = sub.group(1)
                values = extract(metrics, f"{{scenario:{part}}}", PALIER_SECONDS)
                if values:
                    rows.append({**base, "part": part, **values})
    return rows


# --------------------------------------------------------------------------- #
# Agrégation
# --------------------------------------------------------------------------- #
def part_order(part: str) -> tuple[int, int]:
    """Clé de tri : « global » d'abord, puis les paliers par nombre de clients."""
    return (0, 0) if part == "global" else (1, int(part.split("_")[1]))


def group_rows(rows: list[dict]) -> dict:
    """Regroupe les lignes par (scénario, campagne, partie)."""
    groups: dict = defaultdict(list)
    for row in rows:
        groups[(row["scenario"], row["stamp"], row["part"])].append(row)
    return groups


def campaign_labels(rows: list[dict]) -> dict:
    """Étiquette saisie par l'utilisateur pour chaque campagne (scénario, date)."""
    labels: dict = {}
    for row in rows:
        if row["label"]:
            labels[(row["scenario"], row["stamp"])] = row["label"]
    return labels


def summarize(values: list[float]) -> dict | None:
    """Médiane et dispersion d'une série de valeurs (une par répétition)."""
    values = [v for v in values if v is not None]
    if not values:
        return None
    return {
        "median": statistics.median(values),
        "min": min(values),
        "max": max(values),
        "stdev": statistics.stdev(values) if len(values) > 1 else 0.0,
        "n": len(values),
    }


def fmt(stats: dict | None) -> str:
    """Cellule de tableau : « médiane (min–max) »."""
    if stats is None:
        return "n/d"
    return f"{stats['median']:.1f} ({stats['min']:.1f}–{stats['max']:.1f})"


def saturation_point(clients: list[int], throughput: list[float]) -> int | None:
    """Premier palier à partir duquel ajouter des clients n'augmente plus le débit.

    Retourne le nombre de clients du palier où le débit plafonne (le palier
    suivant gagne moins de 10 %), ou None si le débit croît encore au dernier palier.
    """
    for i in range(len(throughput) - 1):
        if throughput[i + 1] < throughput[i] * SATURATION_GAIN:
            return clients[i]
    return None


def sweep_series(parts: dict) -> tuple[list[int], dict]:
    """Clients et statistiques par indicateur pour les paliers d'une campagne B2."""
    paliers = sorted((p for p in parts if p != "global"), key=part_order)
    clients = [int(p.split("_")[1]) for p in paliers]
    keys = ("p50_ms", "p95_ms", "p99_ms", "throughput_rps", "error_pct")
    stats = {k: [summarize([r[k] for r in parts[p]]) for p in paliers] for k in keys}
    return clients, stats


# --------------------------------------------------------------------------- #
# Sorties texte et CSV
# --------------------------------------------------------------------------- #
def build_table(groups: dict, labels: dict) -> tuple[list[str], list[list[str]]]:
    """Construit le tableau de synthèse : (en-têtes, lignes de texte)."""
    headers = ["Scénario", "Campagne", "Partie", "Runs"] + [t for _, t in INDICATORS]
    rows = []
    for (scenario, stamp, part) in sorted(
        groups, key=lambda k: (k[0], k[1], part_order(k[2]))
    ):
        runs = groups[(scenario, stamp, part)]
        campaign = humanize_stamp(stamp) + (f" ({labels[(scenario, stamp)]})" if (scenario, stamp) in labels else "")
        cells = [fmt(summarize([r[key] for r in runs])) for key, _ in INDICATORS]
        rows.append([scenario, campaign, part, str(len(runs))] + cells)
    return headers, rows


def print_table(headers: list[str], rows: list[list[str]]) -> None:
    """Affiche le tableau au format Markdown (collable dans le rapport)."""
    print("| " + " | ".join(headers) + " |")
    print("|" + "---|" * len(headers))
    for row in rows:
        print("| " + " | ".join(row) + " |")
    print("\nCellules : médiane (min–max) sur les répétitions.")


def saturation_lines(groups: dict, labels: dict) -> list[str]:
    """Une phrase par campagne B2 : où la plateforme sature."""
    campaigns: dict = defaultdict(dict)
    for (scenario, stamp, part), runs in groups.items():
        campaigns[(scenario, stamp)][part] = runs
    lines = []
    for (scenario, stamp), parts in sorted(campaigns.items()):
        if not any(p != "global" for p in parts):
            continue
        clients, stats = sweep_series(parts)
        tput = [st["median"] for st in stats["throughput_rps"] if st]
        if len(tput) != len(clients):
            continue
        name = humanize_stamp(stamp)
        if labels.get((scenario, stamp)):
            name += f" ({labels[(scenario, stamp)]})"
        knee = saturation_point(clients, tput)
        where = (f"le débit plafonne dès {knee} clients" if knee
                 else "le débit croît encore au dernier palier (pas de saturation observée)")
        lines.append(f"[{scenario} {name}] débit maximal : {max(tput):.1f} req/s ; {where}.")
    return lines


def campaign_lines(groups: dict, labels: dict) -> list[str]:
    """Une ligne par campagne : scénario, date, étiquette, nombre de répétitions."""
    lines = []
    for scenario, stamp in sorted({(sc, st) for (sc, st, _) in groups}):
        runs = len(groups[(scenario, stamp, "global")]) if (scenario, stamp, "global") in groups else 0
        label = f" · « {labels[(scenario, stamp)]} »" if (scenario, stamp) in labels else ""
        lines.append(f"{scenario} · {humanize_stamp(stamp)}{label} · {runs} répétition(s)")
    return lines


def humanize_stamp(stamp: str) -> str:
    """20261120-153012 -> 20/11/2026 15:30:12."""
    try:
        return datetime.strptime(stamp, "%Y%m%d-%H%M%S").strftime("%d/%m/%Y %H:%M")
    except ValueError:
        return stamp


def write_csv(rows: list[dict], groups: dict, results_dir: Path) -> None:
    """Écrit runs.csv (brut) et summary.csv (agrégé)."""
    runs_path = results_dir / "runs.csv"
    fields = ["scenario", "stamp", "label", "run", "part", "p50_ms", "p95_ms", "p99_ms",
              "max_ms", "throughput_rps", "error_pct", "requests", "start_epoch", "end_epoch",
              "prom_url", "namespace"]
    with runs_path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)

    summary_path = results_dir / "summary.csv"
    with summary_path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(["scenario", "stamp", "part", "indicator", "n_runs",
                         "median", "min", "max", "stdev"])
        for (scenario, stamp, part), runs in sorted(
            groups.items(), key=lambda kv: (kv[0][0], kv[0][1], part_order(kv[0][2]))
        ):
            for key, _ in INDICATORS:
                st = summarize([r[key] for r in runs])
                if st:
                    writer.writerow([scenario, stamp, part, key, st["n"],
                                     round(st["median"], 3), round(st["min"], 3),
                                     round(st["max"], 3), round(st["stdev"], 3)])
    print(f"\nFichiers écrits : {runs_path} et {summary_path}")


# --------------------------------------------------------------------------- #
# Prometheus : données des timelines
# --------------------------------------------------------------------------- #
def timeline_queries(namespace: str) -> dict:
    """Requêtes PromQL des timelines (mêmes expressions que le dashboard P5)."""
    sel = f'namespace="{namespace}"'
    buckets = f"sum by (le) (rate(http_request_duration_highr_seconds_bucket{{{sel}}}[1m]))"
    return {
        "throughput": f'sum(rate(http_requests_total{{{sel},handler=~".*predict.*"}}[1m]))',
        "replicas": f"sum(kube_deployment_status_replicas_available{{{sel}}})",
        "p95": f"histogram_quantile(0.95, {buckets})",
        "cpu": f'sum(rate(container_cpu_usage_seconds_total{{{sel},container!=""}}[1m]))',
        "cpu_limit": f'sum(kube_pod_container_resource_limits{{{sel},resource="cpu",container!=""}})',
    }


def prom_range(base_url: str, query: str, start: float, end: float, step: int):
    """Interroge Prometheus (query_range) ; retourne (instants, valeurs) ou None."""
    qs = urllib.parse.urlencode({"query": query, "start": start, "end": end, "step": step})
    url = f"{base_url.rstrip('/')}/api/v1/query_range?{qs}"
    with urllib.request.urlopen(url, timeout=20) as resp:
        payload = json.load(resp)
    if payload.get("status") != "success":
        raise RuntimeError(payload.get("error", "réponse Prometheus invalide"))
    result = payload["data"]["result"]
    if not result:
        return None
    xs = [float(t) for t, _ in result[0]["values"]]
    # « NaN » et « +Inf » (aucune requête dans la fenêtre) deviennent des trous.
    ys = [y if math.isfinite(y) else math.nan for y in (float(v) for _, v in result[0]["values"])]
    return xs, ys


def fetch_timeline(row: dict, prom_url: str, namespace: str) -> dict:
    """Séries d'un run, avec le temps exprimé en secondes depuis son début."""
    start, end = float(row["start_epoch"]), float(row["end_epoch"])
    series = {}
    for name, query in timeline_queries(namespace).items():
        data = prom_range(prom_url, query, start - PRE_ROLL, end + POST_ROLL, PROM_STEP)
        if data:
            series[name] = ([t - start for t in data[0]], data[1])
    return series


# --------------------------------------------------------------------------- #
# Graphiques
# --------------------------------------------------------------------------- #
def plot_percentiles(plt, scenario, stamps, campaigns, labels, results_dir) -> Path:
    """Percentiles p50/p95/p99 (médiane et min–max des runs), une barre par campagne."""
    fig, ax = plt.subplots(figsize=(8, 4.8))
    names = [("p50_ms", "p50"), ("p95_ms", "p95"), ("p99_ms", "p99")]
    width = 0.8 / len(stamps)
    for idx, stamp in enumerate(stamps):
        runs = campaigns[(scenario, stamp)]["global"]
        stats = [summarize([r[k] for r in runs]) for k, _ in names]
        med = [s["median"] for s in stats]
        err = [[s["median"] - s["min"] for s in stats], [s["max"] - s["median"] for s in stats]]
        xs = [i + (idx - (len(stamps) - 1) / 2) * width for i in range(len(names))]
        bars = ax.bar(xs, med, width * 0.9, yerr=err, capsize=4,
                      label=f"{labels.get((scenario, stamp), stamp)} ({len(runs)} run(s))")
        for bar, value in zip(bars, med):
            ax.annotate(f"{value:.1f}", (bar.get_x() + bar.get_width() / 2, value),
                        ha="center", va="bottom", fontsize=8, xytext=(0, 3),
                        textcoords="offset points")
    ax.set_xticks(range(len(names)))
    ax.set_xticklabels([n for _, n in names])
    ax.set_ylabel("Latence côté client (ms)")
    ax.set_title(f"{scenario} : percentiles de latence (médiane, barres = min–max des runs)")
    ax.legend()
    fig.tight_layout()
    out = results_dir / f"{scenario}-percentiles.png"
    fig.savefig(out, dpi=120)
    plt.close(fig)
    return out


def plot_sweep(plt, scenario, stamps, campaigns, labels, results_dir) -> Path:
    """Courbe de saturation : latence et débit selon le nombre de clients (B2)."""
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(13, 5))
    multiple = len(stamps) > 1
    all_clients: set[int] = set()
    for idx, stamp in enumerate(stamps):
        clients, stats = sweep_series(campaigns[(scenario, stamp)])
        all_clients.update(clients)
        name = labels.get((scenario, stamp), stamp)
        color = f"C{idx}"

        # Latence : p50/p95/p99 pour une campagne ; p95 seul pour comparer plusieurs campagnes
        series = ([("p95_ms", "p95", "-", "o")] if multiple else
                  [("p50_ms", "p50", ":", "^"), ("p95_ms", "p95", "-", "o"), ("p99_ms", "p99", "--", "s")])
        for key, lab, style, marker in series:
            pts = [(c, s) for c, s in zip(clients, stats[key]) if s]
            ax1.errorbar([c for c, _ in pts], [s["median"] for _, s in pts],
                         yerr=[[s["median"] - s["min"] for _, s in pts],
                               [s["max"] - s["median"] for _, s in pts]],
                         marker=marker, ls=style, capsize=3,
                         color=color if multiple else None,
                         label=f"{name} : {lab}" if multiple else lab)

        # Débit et point de saturation
        pts = [(c, s) for c, s in zip(clients, stats["throughput_rps"]) if s]
        xs = [c for c, _ in pts]
        tput = [s["median"] for _, s in pts]
        ax2.errorbar(xs, tput,
                     yerr=[[s["median"] - s["min"] for _, s in pts],
                           [s["max"] - s["median"] for _, s in pts]],
                     marker="o", capsize=3, color=color, label=name)
        knee = saturation_point(xs, tput)
        if knee is not None:
            ax2.axvline(knee, ls=":", color=color, alpha=0.7)
            ax2.annotate(f"saturation\ndès {knee} clients", (knee, max(tput)),
                         xytext=(6, -34), textcoords="offset points", fontsize=8, color=color)

    for ax, title, ylabel in ((ax1, "Latence client selon la charge", "Latence (ms)"),
                              (ax2, "Débit selon la charge", "Débit (req/s)")):
        ax.set_xscale("log")
        ax.set_xticks(sorted(all_clients))
        ax.set_xticklabels(sorted(all_clients))
        ax.minorticks_off()
        ax.set_xlabel("Clients simultanés")
        ax.set_ylabel(ylabel)
        ax.set_title(title)
        ax.grid(alpha=0.3)
        ax.legend(fontsize=8)
    fig.suptitle(f"{scenario} : courbe de saturation (médiane, barres = min–max des runs)")
    fig.tight_layout()
    out = results_dir / f"{scenario}-paliers.png"
    fig.savefig(out, dpi=120)
    plt.close(fig)
    return out


def plot_timeline(plt, scenario, stamp, label, runs: dict, results_dir) -> Path:
    """Débit, réplicas, latence p95 et CPU dans le temps, répétitions superposées."""
    panels = [
        ("throughput", "Débit serveur (req/s)", 1.0),
        ("replicas", "Réplicas disponibles", 1.0),
        ("p95", "Latence p95 serveur (ms)", 1000.0),
        ("cpu", "CPU du namespace (cœurs)", 1.0),
    ]
    fig, axes = plt.subplots(len(panels), 1, figsize=(11, 10), sharex=True)
    first_run = min(runs)
    for ax, (key, title, scale) in zip(axes, panels):
        for run in sorted(runs):
            series = runs[run].get(key)
            if series:
                ax.plot(series[0], [y * scale for y in series[1]], lw=1.5, alpha=0.85,
                        drawstyle="steps-post" if key == "replicas" else "default",
                        label=f"run {run}")
        if key == "cpu" and runs[first_run].get("cpu_limit"):
            xs, ys = runs[first_run]["cpu_limit"]
            ax.plot(xs, ys, color="k", ls="--", lw=1, label="limite totale (run 1)")
        ax.set_ylabel(title, fontsize=9)
        ax.grid(alpha=0.3)
        for t, _ in STAGES.get(scenario, []):
            ax.axvline(t, color="gray", ls=":", lw=0.8)
    for t, text in STAGES.get(scenario, []):
        axes[0].text(t + 3, 1.02, text, transform=axes[0].get_xaxis_transform(),
                     fontsize=8, va="bottom")
    axes[0].legend(fontsize=8, ncol=4, loc="upper right")
    axes[-1].set_xlabel("Secondes depuis le début du run")
    axes[-1].legend(fontsize=8, loc="upper right")
    fig.suptitle(f"{scenario} : {label or stamp} ({len(runs)} répétition(s) superposée(s))", y=0.995)
    fig.tight_layout()
    out = results_dir / f"{scenario}-timeline-{stamp}.png"
    fig.savefig(out, dpi=120)
    plt.close(fig)
    return out


def plot_all(rows: list[dict], groups: dict, labels: dict, results_dir: Path, args) -> list[Path]:
    """Génère tous les graphiques (matplotlib requis). Retourne les PNG produits."""
    produced: list[Path] = []
    try:
        import matplotlib
        matplotlib.use("Agg")  # pas d'écran sur la VM : rendu direct en fichier
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib absent : sudo apt-get install -y python3-matplotlib", file=sys.stderr)
        return produced

    campaigns: dict = defaultdict(dict)
    for (scenario, stamp, part), runs in groups.items():
        campaigns[(scenario, stamp)][part] = runs
    by_scenario: dict = defaultdict(list)
    for scenario, stamp in sorted(campaigns):
        by_scenario[scenario].append(stamp)

    # --- Vues d'ensemble : une figure par scénario (toutes campagnes superposées)
    for scenario, stamps in by_scenario.items():
        if any(p != "global" for stamp in stamps for p in campaigns[(scenario, stamp)]):
            out = plot_sweep(plt, scenario, stamps, campaigns, labels, results_dir)
        else:
            out = plot_percentiles(plt, scenario, stamps, campaigns, labels, results_dir)
        produced.append(out)
        print(f"Graphique : {out}")

    # --- Timelines : nécessitent Prometheus et les fichiers .meta.json
    if args.prometheus == "none":
        return produced
    by_campaign: dict = defaultdict(dict)
    for row in rows:
        if row["part"] == "global" and row["start_epoch"] and row["end_epoch"]:
            if float(row["end_epoch"]) - float(row["start_epoch"]) >= TIMELINE_MIN_SECONDS:
                by_campaign[(row["scenario"], row["stamp"])][row["run"]] = row
    if not by_campaign:
        print("Timelines : aucune campagne longue avec fichier .meta.json (B2 ou B5 lancés "
              "avec run_scenario.sh), ignorées.")
        return produced

    for (scenario, stamp), runs in sorted(by_campaign.items()):
        sample = next(iter(runs.values()))
        prom_url = args.prometheus or sample["prom_url"]
        namespace = args.namespace or sample["namespace"]
        if not prom_url or not namespace:
            print("Timelines : URL Prometheus ou namespace inconnu "
                  "(options --prometheus et --namespace).", file=sys.stderr)
            return produced
        try:
            data = {run: fetch_timeline(row, prom_url, namespace) for run, row in runs.items()}
        except (urllib.error.URLError, OSError, RuntimeError, ValueError) as err:
            print(f"[ATTENTION] Prometheus injoignable ({prom_url} : {err}) : timelines ignorées.",
                  file=sys.stderr)
            return produced
        if not any(data[r] for r in data):
            print(f"[ATTENTION] Prometheus ne renvoie aucune donnée pour {scenario} {stamp} "
                  f"(namespace {namespace}, horloges désynchronisées ?).", file=sys.stderr)
            continue
        out = plot_timeline(plt, scenario, stamp, labels.get((scenario, stamp), ""), data, results_dir)
        produced.append(out)
        print(f"Graphique : {out}")
    return produced


# --------------------------------------------------------------------------- #
# Rapports lisibles (Markdown et PDF)
# --------------------------------------------------------------------------- #
GLOSSARY = [
    ("p50 (médiane)", "La moitié des requêtes répondent plus vite que cette valeur : le temps typique."),
    ("p95", "95 % des requêtes répondent plus vite ; seules les 5 % les plus lentes dépassent."),
    ("p99", "99 % répondent plus vite ; mesure la « queue » de latence, sensible aux cas isolés."),
    ("Médiane (min–max)", "Chaque cellule donne la médiane sur les répétitions, puis l'écart entre le "
                          "meilleur et le pire run : un écart large signale une mesure bruitée."),
    ("Débit", "Requêtes traitées par seconde (par palier pour B2)."),
    ("Saturation", "Palier à partir duquel ajouter des clients ne fait plus croître le débit de "
                   f"plus de {round((SATURATION_GAIN - 1) * 100)} %."),
    ("Latence client / serveur", "k6 mesure côté client (réseau compris, valeur exacte) ; Prometheus "
                                 "mesure côté serveur (valeur estimée par paliers d'histogramme)."),
]


def warning_lines(groups: dict) -> list[str]:
    """Campagnes qui ont moins de répétitions que le protocole (§9) ne l'exige."""
    short = sorted({(s, st) for (s, st, part), runs in groups.items()
                    if part == "global" and len(runs) < MIN_REPETITIONS})
    return [f"{s} ({humanize_stamp(st)}) : moins de {MIN_REPETITIONS} répétitions "
            "(exigence du protocole §9)." for s, st in short]


def write_markdown(headers, rows, groups, labels, pngs, results_dir: Path) -> Path:
    """Écrit rapport-bench.md : tableau, points clés, graphiques, légende."""
    lines = ["# Rapport de benchmark", "",
             f"Généré le {datetime.now():%d/%m/%Y à %H:%M}.", "",
             "## À quoi servent les fichiers CSV ?", "",
             "- **runs.csv** : une ligne par répétition (et par palier pour B2). Il conserve les "
             "mesures détaillées et sert de source de repli pour régénérer ce rapport sans les JSON k6.",
             "- **summary.csv** : une ligne par campagne, partie et indicateur ; il regroupe le nombre "
             "de répétitions, la médiane, le minimum, le maximum et l'écart-type. Il sert à comparer "
             "rapidement les campagnes.",
             "- Les cellules du tableau ci-dessous affichent la médiane (min–max). L'écart-type reste "
             "disponible dans summary.csv.", "", "## Campagnes analysées", ""]
    lines += [f"- {c}" for c in campaign_lines(groups, labels)]
    sat, warn = saturation_lines(groups, labels), warning_lines(groups)
    if sat:
        lines += ["", "## Points clés", ""] + [f"- {t}" for t in sat]
    if warn:
        lines += ["", "## Avertissements", ""] + [f"- {t}" for t in warn]
    lines += ["", "## Résultats", "", "| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)]
    lines += ["| " + " | ".join(r) + " |" for r in rows]
    lines += ["", "Cellules : médiane (min–max) sur les répétitions."]
    if pngs:
        lines += ["", "## Graphiques", ""] + [f"![{p.stem}]({p.name})" for p in pngs]
    lines += ["", "## Comment lire ce rapport", ""] + [f"- **{t}** : {d}" for t, d in GLOSSARY]
    out = results_dir / "rapport-bench.md"
    out.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return out


def write_pdf(headers, rows, groups, labels, pngs, results_dir: Path) -> Path | None:
    """Écrit un rapport PDF A4 paysage lisible : synthèse, tableaux, graphiques et légende."""
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        from matplotlib.backends.backend_pdf import PdfPages
    except ImportError:
        return None

    page = (11.69, 8.27)   # A4 paysage, en pouces
    out = results_dir / "rapport-bench.pdf"

    def save_text_pages(pdf, title: str, blocks: list[tuple[str, list[str]]]) -> None:
        """Compose une ou plusieurs pages avec retour à la ligne et corps lisible."""
        fig = None
        ax = None
        y = 0.86

        def new_page():
            nonlocal fig, ax, y
            if fig is not None:
                pdf.savefig(fig)
                plt.close(fig)
            fig = plt.figure(figsize=page)
            ax = fig.add_axes([0.055, 0.07, 0.89, 0.82])
            ax.axis("off")
            ax.text(0.5, 1.04, title, transform=ax.transAxes, ha="center", va="top",
                    fontsize=23, weight="bold")
            ax.plot([0, 1], [0.98, 0.98], transform=ax.transAxes, color="#315b7d", lw=1.2)
            y = 0.93

        new_page()
        for heading, lines in blocks:
            if not lines:
                continue
            if y < 0.13:
                new_page()
            ax.text(0.01, y, heading, transform=ax.transAxes, fontsize=15,
                    weight="bold", va="top", color="#244f70")
            y -= 0.050
            for line in lines:
                wrapped = textwrap.wrap(str(line), width=122, break_long_words=False,
                                        break_on_hyphens=False) or [""]
                for index, part in enumerate(wrapped):
                    if y < 0.09:
                        new_page()
                    prefix = "• " if index == 0 else "  "
                    ax.text(0.025, y, prefix + part, transform=ax.transAxes,
                            fontsize=10.5, va="top", color="#202020")
                    y -= 0.034
            y -= 0.018
        if fig is not None:
            pdf.savefig(fig)
            plt.close(fig)

    with PdfPages(out) as pdf:
        info = pdf.infodict()
        info["Title"] = "Rapport de benchmark P5"
        info["Subject"] = "Analyse des mesures k6 et comparaison des répétitions"

        # --- Synthèse et explication des fichiers exploités
        cover = [
            ("Campagnes analysées", campaign_lines(groups, labels)),
            ("Points clés", saturation_lines(groups, labels)),
            ("Avertissements du protocole", warning_lines(groups)),
            ("Comprendre les deux CSV", [
                "runs.csv : mesures détaillées, une ligne par répétition (et par palier pour B2). "
                "C'est le journal de référence et il permet de régénérer le rapport si les JSON k6 sont absents.",
                "summary.csv : agrégats par campagne, scénario, partie et indicateur : nombre de runs, "
                "médiane, minimum, maximum et écart-type. C'est le fichier le plus pratique pour comparer.",
                "Dans les tableaux du rapport, chaque valeur est affichée sous la forme médiane (min–max). "
                "L'écart-type reste consultable dans summary.csv.",
            ]),
        ]
        save_text_pages(pdf, "Rapport de benchmark P5", cover)

        # --- Tableaux : largeur de page, caractères plus grands, 12 lignes maximum par page
        by_scenario: dict[str, list[list[str]]] = defaultdict(list)
        for row in rows:
            by_scenario[row[0]].append(row[1:])
        # Huit colonnes : la colonne scénario est portée par le titre de la page.
        column_widths = [0.19, 0.08, 0.05, 0.135, 0.135, 0.135, 0.15, 0.12]
        for scenario, scenario_rows in sorted(by_scenario.items()):
            for first in range(0, len(scenario_rows), 12):
                chunk = scenario_rows[first:first + 12]
                fig = plt.figure(figsize=page)
                ax = fig.add_axes([0.035, 0.12, 0.93, 0.76])
                ax.axis("off")
                fig.text(0.5, 0.94, f"{scenario} : résultats", ha="center", fontsize=21,
                         weight="bold", color="#244f70")
                table = ax.table(cellText=chunk, colLabels=headers[1:],
                                 colWidths=column_widths, bbox=[0.0, 0.02, 1.0, 0.91],
                                 cellLoc="center")
                table.auto_set_font_size(False)
                table.set_fontsize(8.5 if len(chunk) > 8 else 9.0)
                for (r, _c), cell in table.get_celld().items():
                    cell.set_edgecolor("#b7c5d0")
                    if r == 0:
                        cell.set_facecolor("#d9e6ef")
                        cell.set_text_props(weight="bold", color="#173d59")
                    elif r % 2 == 0:
                        cell.set_facecolor("#f3f6f8")
                fig.text(0.5, 0.055,
                         "Chaque cellule : médiane (minimum–maximum). Le nombre de runs figure dans la colonne dédiée.",
                         ha="center", fontsize=10, color="#555555")
                pdf.savefig(fig)
                plt.close(fig)

        # --- Graphiques : une page par figure
        for png in pngs:
            fig = plt.figure(figsize=page)
            ax = fig.add_axes([0.035, 0.055, 0.93, 0.87])
            ax.imshow(plt.imread(png))
            ax.axis("off")
            fig.text(0.5, 0.965, png.stem, ha="center", fontsize=14,
                     weight="bold", color="#244f70")
            pdf.savefig(fig)
            plt.close(fig)

        # --- Définitions
        glossary_blocks = [
            ("Définitions", [f"{title} : {description}" for title, description in GLOSSARY]),
            ("Méthode et précautions d'interprétation", [
                f"Le protocole de référence demande au moins {MIN_REPETITIONS} répétitions par scénario. "
                "Une campagne avec moins de répétitions est signalée ; sa dispersion ne peut pas être estimée solidement.",
                f"Pour B2, le palier de saturation est repéré lorsque le débit progresse de moins de "
                f"{round((SATURATION_GAIN - 1) * 100)} % entre deux paliers consécutifs.",
                "Le p95 est le 95e percentile : 95 % des requêtes mesurées sont sous cette valeur.",
                "Le débit global d'une campagne B2 est calculé par k6 sur l'ensemble du scénario ; "
                "les lignes palier_1, palier_5, etc. décrivent les phases de charge séparément.",
                "Une courbe de saturation observée sur une seule répétition est indicative ; il faut "
                "répéter le scénario pour confirmer le comportement.",
            ]),
        ]
        save_text_pages(pdf, "Comment lire ce rapport", glossary_blocks)
    return out


# --------------------------------------------------------------------------- #
# Programme principal
# --------------------------------------------------------------------------- #
def main() -> int:
    parser = argparse.ArgumentParser(description="Synthèse et graphiques des benchmarks k6.")
    parser.add_argument("--results", default="results", help="dossier des JSON k6 (défaut : ./results)")
    parser.add_argument("--no-plot", action="store_true", help="n'écrit ni graphiques ni timelines")
    parser.add_argument("--plot", action="store_true", help=argparse.SUPPRESS)  # ancien nom, sans effet
    parser.add_argument("--prometheus", default=None,
                        help="URL de Prometheus pour les timelines (défaut : celle du .meta.json ; 'none' = sans)")
    parser.add_argument("--namespace", default=None, help="namespace de l'appli (défaut : celui du .meta.json)")
    args = parser.parse_args()

    results_dir = Path(args.results).expanduser()
    if not results_dir.is_dir():
        print(f"[ERREUR] Dossier introuvable : {results_dir}", file=sys.stderr)
        return 1

    rows = load_runs(results_dir)
    if not rows:
        print("[ERREUR] Aucun résultat exploitable : il faut des JSON k6 ou un runs.csv "
              "avec les colonnes scenario, stamp, run, part et les indicateurs.\n"
              "Lance d'abord : ./run_scenario.sh b1", file=sys.stderr)
        return 1

    groups = group_rows(rows)
    labels = campaign_labels(rows)
    headers, table_rows = build_table(groups, labels)
    print_table(headers, table_rows)
    print()
    for line in saturation_lines(groups, labels):
        print(line)

    # Rappel du protocole : au moins 3 répétitions par scénario.
    for line in warning_lines(groups):
        print(f"[ATTENTION] {line}", file=sys.stderr)

    write_csv(rows, groups, results_dir)
    pngs = [] if args.no_plot else plot_all(rows, groups, labels, results_dir, args)
    print(f"Rapport Markdown : {write_markdown(headers, table_rows, groups, labels, pngs, results_dir)}")
    if not args.no_plot:
        pdf = write_pdf(headers, table_rows, groups, labels, pngs, results_dir)
        if pdf:
            print(f"Rapport PDF : {pdf}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

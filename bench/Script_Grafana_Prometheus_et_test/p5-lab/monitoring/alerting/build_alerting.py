#!/usr/bin/env python3
"""Génère le provisioning des alertes Grafana à partir de alert-rules.yaml.

Entrée  : alert-rules.yaml (format simplifié, modifiable par l'utilisateur).
Sortie  : un fichier de valeurs Helm (values-alerting.yaml) qui contient, sous
          ``grafana.alerting`` :
            - rules.yaml         les règles d'alerte ;
            - contactpoints.yaml le point de contact (courriel) ;
            - policies.yaml      la politique de notification (tout part vers ce point).

Le fichier produit est passé à Helm avec une seconde option -f : Helm le fusionne
avec values-monitoring.yaml.

Usage :
  python3 build_alerting.py --rules alert-rules.yaml --out values-alerting.yaml \\
      --namespace test --app ouahlespod --email alertes@p5.local

Nécessite PyYAML (paquet python3-yaml).
"""
from __future__ import annotations

import argparse
import hashlib
import math
import re
import sys
import unicodedata
from pathlib import Path

try:
    import yaml
except ImportError:  # message clair plutôt qu'une trace Python
    sys.exit("[ERREUR] PyYAML est requis : sudo apt-get install -y python3-yaml")

OPERATORS = {"gt", "lt"}
SEVERITIES = {"info", "warning", "critical"}
NO_DATA_STATES = {"OK": "OK", "NoData": "NoData", "Alerting": "Alerting"}
DURATION_RE = re.compile(r"^\d+(s|m|h)$")
FOLDER = "P5"                 # dossier Grafana où apparaissent les règles
GROUP_NAME = "p5-plateforme"  # groupe d'évaluation
CONTACT_POINT = "p5-email"    # nom du point de contact créé
QUERY_WINDOW_SECONDS = 600    # fenêtre de la requête d'alerte (10 min)


class RuleError(Exception):
    """Erreur dans le fichier de règles (message destiné à l'utilisateur)."""


def check_no_braces(text: str, where: str) -> None:
    """Refuse « {{ » : Helm interpréterait ces doubles accolades comme un gabarit."""
    if "{{" in text or "}}" in text:
        raise RuleError(f"{where} : les doubles accolades {{{{ }}}} sont interdites "
                        "(Helm les interpréterait). Utilise des accolades simples.")


def substitute(text: str, namespace: str, app: str) -> str:
    """Remplace les repères __NAMESPACE__ et __APP__."""
    return text.replace("__NAMESPACE__", namespace).replace("__APP__", app)


def one_line(text: str) -> str:
    """Replie une requête écrite sur plusieurs lignes en une seule (espaces normalisés)."""
    return " ".join(str(text).split())


def make_uid(title: str) -> str:
    """Identifiant stable et valide (<= 40 caractères) dérivé du titre."""
    # « é » devient « e » (décomposition Unicode) avant de retirer les caractères non ASCII
    ascii_title = unicodedata.normalize("NFKD", title).encode("ascii", "ignore").decode()
    slug = re.sub(r"[^a-z0-9]+", "-", ascii_title.lower()).strip("-")
    digest = hashlib.sha1(title.encode("utf-8")).hexdigest()[:8]
    return f"p5-{slug[:24].strip('-')}-{digest}"


def build_rule(raw: dict, index: int, namespace: str, app: str, datasource_uid: str) -> dict | None:
    """Traduit une règle simplifiée en règle de provisioning Grafana."""
    title = str(raw.get("title", "")).strip()
    where = f"règle n°{index} ({title or 'sans titre'})"
    if not title:
        raise RuleError(f"règle n°{index} : le champ « title » est obligatoire.")
    enabled = raw.get("enabled", True)
    if not isinstance(enabled, bool):
        raise RuleError(f"{where} : « enabled » doit être true ou false (booléen YAML).")
    if enabled is False:
        return None                                   # règle désactivée : ignorée

    expr = raw.get("expr")
    if not isinstance(expr, str) or not expr.strip():
        raise RuleError(f"{where} : le champ « expr » (requête PromQL) doit être une chaîne non vide.")
    operator = str(raw.get("operator", "gt"))
    if operator not in OPERATORS:
        raise RuleError(f"{where} : operator doit valoir gt ou lt (reçu : {operator}).")
    try:
        threshold = float(raw["threshold"])
    except (KeyError, TypeError, ValueError):
        raise RuleError(f"{where} : « threshold » doit être un nombre.") from None
    if not math.isfinite(threshold):
        raise RuleError(f"{where} : « threshold » doit être un nombre fini (pas NaN ou infini).")
    duration = str(raw.get("for", "2m"))
    if not DURATION_RE.match(duration):
        raise RuleError(f"{where} : « for » doit ressembler à 30s, 2m ou 1h (reçu : {duration}).")
    severity = str(raw.get("severity", "warning"))
    if severity not in SEVERITIES:
        raise RuleError(f"{where} : severity doit valoir {', '.join(sorted(SEVERITIES))}.")
    no_data = str(raw.get("no_data", "OK"))
    if no_data not in NO_DATA_STATES:
        raise RuleError(f"{where} : no_data doit valoir OK, NoData ou Alerting.")

    expr = one_line(substitute(str(expr), namespace, app))
    summary = substitute(str(raw.get("summary", title)), namespace, app)
    for text, label in ((expr, "expr"), (summary, "summary"), (title, "title")):
        check_no_braces(text, f"{where}, champ {label}")

    window = {"from": QUERY_WINDOW_SECONDS, "to": 0}
    expression_ds = {"type": "__expr__", "uid": "__expr__"}
    return {
        "uid": make_uid(title),
        "title": title,
        "condition": "C",                              # l'alerte suit l'étape C (seuil)
        "data": [
            {   # A : la requête Prometheus (valeur instantanée)
                "refId": "A",
                "relativeTimeRange": window,
                "datasourceUid": datasource_uid,
                "model": {"refId": "A", "expr": expr, "instant": True, "range": False,
                          "datasource": {"type": "prometheus", "uid": datasource_uid}},
            },
            {   # B : ne garder que la dernière valeur de chaque série
                "refId": "B",
                "relativeTimeRange": window,
                "datasourceUid": "__expr__",
                "model": {"refId": "B", "type": "reduce", "expression": "A",
                          "reducer": "last", "datasource": expression_ds},
            },
            {   # C : comparer au seuil
                "refId": "C",
                "relativeTimeRange": window,
                "datasourceUid": "__expr__",
                "model": {"refId": "C", "type": "threshold", "expression": "B",
                          "conditions": [{"evaluator": {"type": operator, "params": [threshold]}}],
                          "datasource": expression_ds},
            },
        ],
        "noDataState": NO_DATA_STATES[no_data],
        "execErrState": "Error",
        "for": duration,
        "annotations": {"summary": summary},
        "labels": {"severity": severity},
        "isPaused": False,
    }


EMAIL_RE = re.compile(r"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}$")


def normalize_addresses(raw: str) -> str:
    """Valide la liste d'adresses (séparées par ; ou , ou espace) et la renvoie au
    format de Grafana, séparée par des « ; »."""
    addresses = [a for a in re.split(r"[;,\s]+", raw.strip()) if a]
    if not addresses:
        raise RuleError("aucune adresse e-mail fournie pour le point de contact.")
    for address in addresses:
        if not EMAIL_RE.match(address):
            raise RuleError(f"adresse e-mail invalide : « {address} » (attendu : nom@domaine).")
    return ";".join(addresses)


def build_values(config: dict, namespace: str, app: str, email: str, datasource_uid: str) -> tuple[dict, int]:
    """Construit les valeurs Helm. Retourne (valeurs, nombre de règles actives)."""
    for value, label in ((namespace, "namespace"), (app, "app"), (datasource_uid, "datasource UID")):
        if not isinstance(value, str) or not value.strip() or not re.fullmatch(r"[A-Za-z0-9_.-]+", value):
            raise RuleError(f"Valeur « {label} » invalide : seuls lettres, chiffres, point, tiret et underscore sont acceptés.")

    raw_rules = config.get("rules")
    if not isinstance(raw_rules, list) or not raw_rules:
        raise RuleError("le fichier doit contenir une liste « rules » non vide.")

    interval = str(config.get("interval", "1m"))
    if not DURATION_RE.match(interval):
        raise RuleError(f"« interval » doit ressembler à 30s ou 1m (reçu : {interval}).")

    rules, titles, delete_rules = [], set(), []
    for index, raw in enumerate(raw_rules, start=1):
        if not isinstance(raw, dict):
            raise RuleError(f"règle n°{index} : un bloc « clé: valeur » est attendu.")
        if raw.get("enabled", True) is False:
            title = str(raw.get("title", "")).strip()
            if not title:
                raise RuleError(f"règle n°{index} : le champ « title » est obligatoire, même pour une règle désactivée.")
            delete_rules.append({"orgId": 1, "uid": make_uid(title)})
            continue
        rule = build_rule(raw, index, namespace, app, datasource_uid)
        if rule is None:
            continue
        if rule["title"] in titles:
            raise RuleError(f"le titre « {rule['title']} » est utilisé deux fois (il doit être unique).")
        titles.add(rule["title"])
        rules.append(rule)

    provisioning = {
        "rules.yaml": {
            "apiVersion": 1,
            # Aucune règle active : liste de groupes vide. Les règles désactivées
            # sont explicitement supprimées par UID (Grafana ne devine pas leur retrait).
            "groups": [{"orgId": 1, "name": GROUP_NAME, "folder": FOLDER,
                        "interval": interval, "rules": rules}] if rules else [],
            "deleteRules": delete_rules,
        },
        "contactpoints.yaml": {
            "apiVersion": 1,
            "contactPoints": [{
                "orgId": 1, "name": CONTACT_POINT,
                "receivers": [{"uid": CONTACT_POINT, "type": "email",
                               "settings": {"addresses": normalize_addresses(email), "singleEmail": False}}],
            }],
        },
        "policies.yaml": {   # politique racine : toutes les alertes vont au point de contact
            "apiVersion": 1,
            "policies": [{"orgId": 1, "receiver": CONTACT_POINT,
                          "group_by": ["alertname"], "group_wait": "10s",
                          "group_interval": "1m", "repeat_interval": "4h"}],
        },
    }
    return {"grafana": {"alerting": provisioning}}, len(rules)


def build_disabled_values(config: dict) -> dict:
    """Construit le provisioning qui retire les règles et le contact P5 puis réinitialise la politique."""
    raw_rules = config.get("rules", [])
    if not isinstance(raw_rules, list):
        raise RuleError("le champ « rules » doit être une liste YAML.")
    delete_rules = []
    seen = set()
    for index, raw in enumerate(raw_rules, start=1):
        if not isinstance(raw, dict):
            raise RuleError(f"règle n°{index} : un bloc « clé: valeur » est attendu.")
        title = str(raw.get("title", "")).strip()
        if not title:
            raise RuleError(f"règle n°{index} : le champ « title » est obligatoire.")
        uid = make_uid(title)
        if uid not in seen:
            delete_rules.append({"orgId": 1, "uid": uid})
            seen.add(uid)
    provisioning = {
        "rules.yaml": {"apiVersion": 1, "groups": [], "deleteRules": delete_rules},
        "contactpoints.yaml": {
            "apiVersion": 1, "contactPoints": [],
            "deleteContactPoints": [{"orgId": 1, "uid": CONTACT_POINT}],
        },
        "policies.yaml": {"apiVersion": 1, "resetPolicies": [1]},
    }
    return {"grafana": {"alerting": provisioning}}


def main() -> int:
    parser = argparse.ArgumentParser(description="Génère le provisioning des alertes Grafana.")
    parser.add_argument("--rules", required=True, help="fichier alert-rules.yaml")
    parser.add_argument("--out", required=True, help="fichier de valeurs Helm à écrire")
    parser.add_argument("--namespace", required=True, help="namespace de l'appli")
    parser.add_argument("--app", required=True, help="nom de l'appli")
    parser.add_argument("--email", required=True, help="adresse destinataire des alertes")
    parser.add_argument("--datasource-uid", default="prometheus",
                        help="uid de la source Prometheus dans Grafana (défaut : prometheus)")
    parser.add_argument("--disable", action="store_true",
                        help="supprime les ressources d'alerte P5 et réinitialise la politique de notification")
    args = parser.parse_args()

    try:
        config = yaml.safe_load(Path(args.rules).read_text(encoding="utf-8"))
        if not isinstance(config, dict):
            raise RuleError("le fichier doit être un mapping YAML (interval, rules).")
        if args.disable:
            values = build_disabled_values(config)
            count = 0
        else:
            values, count = build_values(config, args.namespace, args.app, args.email, args.datasource_uid)
    except yaml.YAMLError as err:
        print(f"[ERREUR] {args.rules} : YAML invalide ({err})", file=sys.stderr)
        return 1
    except (RuleError, OSError) as err:
        print(f"[ERREUR] {args.rules} : {err}", file=sys.stderr)
        return 1

    header = ("# Généré par build_alerting.py à partir de alert-rules.yaml : ne pas éditer.\n"
              "# Modifie alert-rules.yaml puis relance ./install.sh --only monitoring.\n")
    Path(args.out).write_text(
        header + yaml.safe_dump(values, sort_keys=False, allow_unicode=True, width=10_000),
        encoding="utf-8")
    if args.disable:
        print(f"Alertes P5 désactivées (suppression des règles/contact point) -> {args.out}")
    else:
        print(f"{count} règle(s) d'alerte active(s) -> {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

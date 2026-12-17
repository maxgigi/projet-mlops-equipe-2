#!/usr/bin/env bash
# =============================================================================
# scripts/30_monitoring.sh : Prometheus + Grafana (OBS-2)    [S'EXÉCUTE SUR LAB-K8S]
#
# Étape 5 du guide. Ce script :
#   1. crée le namespace de monitoring ;
#   2. crée le Secret « grafana-admin » (mot de passe aléatoire, jamais dans
#      Git : exigence ENG-2) s'il n'existe pas déjà ;
#   3. déploie Mailpit (SMTP de test) et active le SMTP dans Grafana (optionnel) ;
#   4. génère ~/p5/k8s/values-monitoring.yaml ;
#   5. installe (ou met à jour) kube-prometheus-stack avec Helm ;
#   6. crée le ServiceMonitor et provisionne les dashboards P5 ;
#   6b. crée les règles d'alerte et le point de contact (fichier alert-rules.yaml) ;
#   7. installe les port-forward systemd ; 8. définit le dashboard d'accueil
#      qui survivent aux redémarrages de la VM.
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
load_config
export KUBECONFIG="${HOME}/.kube/config"
K8S_EFFECTIVE_MODE="$(load_k8s_mode)"

# Réglages SMTP/Mailpit : valeurs par défaut si config.env est antérieur à cette option.
MAILPIT_ENABLED="${MAILPIT_ENABLED:-oui}"
MAILPIT_NODE_PORT="${MAILPIT_NODE_PORT:-30825}"
SMTP_FROM="${SMTP_FROM:-grafana@p5.local}"
MAILPIT_MEM_LIMIT="${MAILPIT_MEM_LIMIT:-128Mi}"
# Ressources, collecte et stockage (valeurs par défaut si config.env est plus ancien).
PROM_CPU_REQUEST="${PROM_CPU_REQUEST:-200m}"
PROM_MEM_REQUEST="${PROM_MEM_REQUEST:-512Mi}"
PROM_MEM_LIMIT="${PROM_MEM_LIMIT:-1Gi}"
APP_SCRAPE_INTERVAL="${APP_SCRAPE_INTERVAL:-15s}"
ALERTMANAGER_ENABLED="${ALERTMANAGER_ENABLED:-non}"
PERSISTENCE_ENABLED="${PERSISTENCE_ENABLED:-non}"
PROM_STORAGE_SIZE="${PROM_STORAGE_SIZE:-5Gi}"
GRAFANA_STORAGE_SIZE="${GRAFANA_STORAGE_SIZE:-1Gi}"
# Alertes et courriels (valeurs par défaut si config.env est plus ancien).
ALERTING_ENABLED="${ALERTING_ENABLED:-oui}"
ALERT_EMAIL="${ALERT_EMAIL:-alertes@p5.local}"
ALERT_SMTP_REAL="${ALERT_SMTP_REAL:-non}"
SMTP_HOST="${SMTP_HOST:-}"
SMTP_USER="${SMTP_USER:-}"
SMTP_TLS="${SMTP_TLS:-MandatoryStartTLS}"
PROM_DATASOURCE_UID="${PROM_DATASOURCE_UID:-prometheus}"

K8S_DIR="${HOME}/p5/k8s"
# Sur un cluster partagé, utiliser un nom propre au pôle pour éviter les
# collisions avec la release de monitoring d'une autre équipe.
if [[ "${K8S_EFFECTIVE_MODE}" == "existing" ]]; then
  RELEASE="p5-kps"
else
  RELEASE="kps"
fi
mkdir -p "${K8S_DIR}"

# --- 0. Une seule pile de monitoring par cluster -----------------------------
# kube-prometheus-stack crée des objets valables pour TOUT le cluster (ClusterRole,
# webhooks...) nommés d'après la release Helm. Le nom de release P5 est distinct
# sur un cluster partagé ; on détecte une même release dans un autre namespace. On détecte le cas AVANT de créer
# quoi que ce soit.
OTHER_NS="$(helm list -A --filter "^${RELEASE}\$" 2>/dev/null \
  | awk -v ns="${MONITORING_NAMESPACE}" 'NR > 1 && $2 != ns { print $2; exit }')"
if [[ -n "${OTHER_NS}" ]]; then
  die "Une release Helm « ${RELEASE} » existe déjà dans le namespace « ${OTHER_NS} ».
    Réutilise ce namespace uniquement si cette release appartient bien à P5 ; sinon choisis un autre nom de namespace. Ne supprime pas la release d'un autre pôle."
fi

# --- 1. Namespace ------------------------------------------------------------
step "Namespace de monitoring : ${MONITORING_NAMESPACE}"
if [[ "${APP_NAMESPACE}" == "${MONITORING_NAMESPACE}" ]]; then
  die "APP_NAMESPACE et MONITORING_NAMESPACE doivent être distincts."
fi
# Namespace dédié et marqué : protège les ressources des autres pôles.
ensure_p5_namespace "${MONITORING_NAMESPACE}" "monitoring"

# --- 2. Secret du mot de passe Grafana --------------------------------------
step "Secret grafana-admin"
if kubectl -n "${MONITORING_NAMESPACE}" get secret grafana-admin >/dev/null 2>&1; then
  # On ne régénère JAMAIS un secret existant : Grafana a déjà enregistré
  # l'ancien mot de passe dans sa base, le changer casserait la connexion.
  ok "Le Secret existe déjà : conservé tel quel."
else
  kubectl -n "${MONITORING_NAMESPACE}" create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -base64 18)"
  ok "Secret créé (mot de passe aléatoire, stocké uniquement dans le cluster)."
fi

# --- 3. Mailpit : serveur SMTP de test (optionnel) --------------------------
# Mailpit est facultatif : une erreur sur son NodePort ou son déploiement ne doit
# pas empêcher la mise à jour Prometheus/Grafana (dont le récepteur Remote Write).
SMTP_ENV_BLOCK=""   # envFromSecret éventuel pour un SMTP authentifié
SMTP_INI_BLOCK=""   # section [smtp] de grafana.ini (vide = pas de SMTP)
MAILPIT_READY=0
if [[ "${MAILPIT_ENABLED}" == "oui" ]]; then
  step "Déploiement de Mailpit (SMTP de test)"
  MAILPIT_PORT_OWNER="$(nodeport_owner "${MAILPIT_NODE_PORT}" 2>/dev/null || true)"
  if [[ -n "${MAILPIT_PORT_OWNER}" && "${MAILPIT_PORT_OWNER}" != "${MONITORING_NAMESPACE}/mailpit-ui" ]]; then
    warn "Mailpit ignoré : le NodePort ${MAILPIT_NODE_PORT} est déjà utilisé par ${MAILPIT_PORT_OWNER}."
    warn "Prometheus/Grafana continueront leur installation ; les e-mails via Mailpit resteront indisponibles."
  else
    if kubectl apply -f - <<MAILPIT
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mailpit
  namespace: ${MONITORING_NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels: {app: mailpit}
  template:
    metadata:
      labels: {app: mailpit}
    spec:
      containers:
        - name: mailpit
          image: axllent/mailpit:latest
          ports:
            - {name: smtp, containerPort: 1025}
            - {name: http, containerPort: 8025}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits:   {memory: ${MAILPIT_MEM_LIMIT}}
---
apiVersion: v1
kind: Service
metadata:
  name: mailpit
  namespace: ${MONITORING_NAMESPACE}
spec:
  selector: {app: mailpit}
  ports:
    - {name: smtp, port: 1025, targetPort: 1025}
    - {name: http, port: 8025, targetPort: 8025}
---
apiVersion: v1
kind: Service
metadata:
  name: mailpit-ui
  namespace: ${MONITORING_NAMESPACE}
spec:
  type: NodePort
  selector: {app: mailpit}
  ports:
    - {name: http, port: 8025, targetPort: 8025, nodePort: ${MAILPIT_NODE_PORT}}
MAILPIT
    then
      if kubectl -n "${MONITORING_NAMESPACE}" rollout status deploy/mailpit --timeout=120s; then
        MAILPIT_READY=1
        ok "Mailpit déployé et prêt."
      else
        warn "Mailpit n'est pas prêt après 120 s ; Grafana/Prometheus continueront sans SMTP Mailpit."
      fi
    else
      warn "Échec de création des ressources Mailpit ; Grafana/Prometheus continueront sans SMTP Mailpit."
    fi
  fi

  if [[ "${MAILPIT_READY}" == "1" ]]; then
    printf -v SMTP_INI_BLOCK '%s\n' \
      "    # Envoi de courriels (alertes) via Mailpit" \
      "    smtp:" \
      "      enabled: true" \
      "      host: mailpit.${MONITORING_NAMESPACE}.svc.cluster.local:1025" \
      "      from_address: ${SMTP_FROM}" \
      "      from_name: Grafana P5" \
      "      startTLS_policy: NoStartTLS    # Mailpit n'utilise pas de chiffrement"
    info "Interface Mailpit : http://<IP de lab-k8s>:${MAILPIT_NODE_PORT}"
  else
    info "SMTP Mailpit non configuré pour cette exécution ; la mise à jour du monitoring continue."
  fi
else
  info "Mailpit désactivé : pas de configuration SMTP."
fi

# --- 3b. Courriels d'alerte : SMTP réel (optionnel) et règles d'alerte ------
GRAFANA_RESTART_NEEDED=0   # passe à 1 si le mot de passe SMTP change (lu au démarrage de Grafana)

if [[ "${ALERT_SMTP_REAL}" == "oui" ]]; then
  step "SMTP réel : ${SMTP_HOST}"
  # install.sh dépose le mot de passe dans un fichier temporaire (droits 600) : il n'est
  # jamais écrit dans config.env ni dans Git. On le range dans un Secret Kubernetes,
  # lu par Grafana comme variable d'environnement, puis on supprime le fichier.
  # --from-file (et non --from-literal) : le mot de passe n'apparaît pas dans les arguments
  # de la commande, donc pas dans la liste des processus (ps) de la VM.
  PASS_FILE="${HOME}/.p5-smtp-pass"
  if [[ -f "${PASS_FILE}" ]]; then
    kubectl -n "${MONITORING_NAMESPACE}" create secret generic grafana-smtp \
      --from-file=GF_SMTP_PASSWORD="${PASS_FILE}" --dry-run=client -o yaml | kubectl apply -f -
    rm -f "${PASS_FILE}"
    GRAFANA_RESTART_NEEDED=1
    ok "Mot de passe SMTP enregistré dans le Secret grafana-smtp (fichier temporaire supprimé)."
  elif ! kubectl -n "${MONITORING_NAMESPACE}" get secret grafana-smtp >/dev/null 2>&1; then
    # Le chart référence ce Secret : il doit exister, même vide, sinon le pod ne démarre pas.
    kubectl -n "${MONITORING_NAMESPACE}" create secret generic grafana-smtp --from-literal=GF_SMTP_PASSWORD=""
    warn "Aucun mot de passe SMTP fourni : le serveur doit accepter l'envoi sans authentification."
  else
    ok "Secret grafana-smtp existant conservé."
  fi

  SMTP_ENV_BLOCK="  envFromSecret: grafana-smtp   # fournit GF_SMTP_PASSWORD"
  smtp_lines=("    # Envoi de courriels via un serveur SMTP réel"
              "    smtp:"
              "      enabled: true"
              "      host: \"${SMTP_HOST}\"")
  [[ -n "${SMTP_USER}" ]] && smtp_lines+=("      user: \"${SMTP_USER}\"")
  smtp_lines+=("      from_address: \"${SMTP_FROM}\"")
  smtp_lines+=("      from_name: Grafana P5"
               "      startTLS_policy: ${SMTP_TLS}")
  printf -v SMTP_INI_BLOCK '%s\n' "${smtp_lines[@]}"   # remplace le bloc Mailpit éventuel
elif [[ "${ALERTING_ENABLED}" == "oui" && "${MAILPIT_ENABLED}" != "oui" ]]; then
  warn "Alertes activées sans Mailpit ni SMTP réel : aucun courriel ne pourra partir."
fi

HELM_EXTRA=()   # le fichier est toujours passé : il permet aussi de retirer proprement les alertes
ALERT_SRC="${ROOT_DIR}/monitoring/alerting"
ALERT_RULES="${ALERT_SRC}/alert-rules.yaml"
[[ -f "${ALERT_RULES}" ]] || die "Fichier de règles introuvable : ${ALERT_RULES}"
python3 -c "import yaml" 2>/dev/null \
  || sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y python3-yaml
if [[ "${ALERTING_ENABLED}" == "oui" ]]; then
  step "Règles d'alerte et point de contact Grafana"
  python3 "${ALERT_SRC}/build_alerting.py" \
    --rules "${ALERT_RULES}" --out "${K8S_DIR}/values-alerting.yaml" \
    --namespace "${APP_NAMESPACE}" --app "${APP_NAME}" --email "${ALERT_EMAIL}" \
    --datasource-uid "${PROM_DATASOURCE_UID}" \
    || die "Règles d'alerte invalides : corrige monitoring/alerting/alert-rules.yaml puis relance."
  ok "Point de contact « p5-email » -> ${ALERT_EMAIL}"
else
  step "Désactivation des alertes P5"
  python3 "${ALERT_SRC}/build_alerting.py" \
    --rules "${ALERT_RULES}" --out "${K8S_DIR}/values-alerting.yaml" \
    --namespace "${APP_NAMESPACE}" --app "${APP_NAME}" --email "${ALERT_EMAIL}" \
    --datasource-uid "${PROM_DATASOURCE_UID}" --disable \
    || die "Impossible de générer le retrait des alertes P5."
fi
HELM_EXTRA=(-f "${K8S_DIR}/values-alerting.yaml")

# --- Dashboard d'accueil : ConfigMap créé AVANT Helm -------------------------
# Grafana monte ce ConfigMap dans son conteneur pour lire le JSON dès son démarrage.
# Le sidecar utilise le même ConfigMap pour provisionner le dashboard dans la liste.
HOME_DASH_SRC="${ROOT_DIR}/monitoring/dashboards/p5-kubernetes-overview.json"
[[ -f "${HOME_DASH_SRC}" ]] || die "Dashboard d'accueil introuvable : ${HOME_DASH_SRC}"
sed \
  -e "s|__APP_NAMESPACE__|${APP_NAMESPACE}|g" \
  -e "s|__PROM_DATASOURCE_UID__|${PROM_DATASOURCE_UID}|g" \
  "${HOME_DASH_SRC}" > "${K8S_DIR}/p5-kubernetes-overview.json"
kubectl -n "${MONITORING_NAMESPACE}" create configmap p5-dashboard-kubernetes-overview \
  --from-file=p5-kubernetes-overview.json="${K8S_DIR}/p5-kubernetes-overview.json" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "${MONITORING_NAMESPACE}" label configmap p5-dashboard-kubernetes-overview \
  grafana_dashboard=1 --overwrite
kubectl -n "${MONITORING_NAMESPACE}" annotate configmap p5-dashboard-kubernetes-overview \
  grafana_folder="P5 - Observabilité" --overwrite
ok "Dashboard d'accueil préparé : P5 - Kubernetes Overview."

# Provisionne un dashboard à partir du JSON versionné du dépôt. Les ConfigMaps
# sont créés AVANT Helm : le sidecar Grafana les découvre dès son premier démarrage.
provision_p5_dashboard() {
  local filename="$1" configmap="$2" source_file rendered_file
  source_file="${ROOT_DIR}/monitoring/dashboards/${filename}"
  rendered_file="${K8S_DIR}/${filename}"
  [[ -f "${source_file}" ]] || die "Dashboard introuvable : ${source_file}"
  sed \
    -e "s|__APP_NAMESPACE__|${APP_NAMESPACE}|g" \
    -e "s|__PROM_DATASOURCE_UID__|${PROM_DATASOURCE_UID}|g" \
    "${source_file}" > "${rendered_file}"
  kubectl -n "${MONITORING_NAMESPACE}" create configmap "${configmap}" \
    --from-file="${filename}=${rendered_file}" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n "${MONITORING_NAMESPACE}" label configmap "${configmap}" \
    grafana_dashboard=1 --overwrite
  kubectl -n "${MONITORING_NAMESPACE}" annotate configmap "${configmap}" \
    grafana_folder="P5 - Observabilité" --overwrite
  ok "Dashboard provisionné : ${filename} -> ${configmap} (P5 - Observabilité)."
}

# UID p5-plateforme est conservé afin de mettre à jour le dashboard existant
# sans en créer un doublon ; seul son titre affiché devient Infrastructure Overview.
provision_p5_dashboard "p5-plateforme.json" "p5-dashboard-plateforme"
provision_p5_dashboard "p5-kubernetes-resources.json" "p5-dashboard-kubernetes-resources"
provision_p5_dashboard "p5-mlops-inference.json" "p5-dashboard-mlops-inference"
provision_p5_dashboard "p5-benchmark-monitoring.json" "p5-dashboard-benchmark-monitoring"

# --- 4. Valeurs Helm ---------------------------------------------------------
# Alertmanager : le chart attend un booléen true/false.
AM_ENABLED="false"
[[ "${ALERTMANAGER_ENABLED}" == "oui" ]] && AM_ENABLED="true"

# Stockage persistant (optionnel). Sans lui, Prometheus et Grafana perdent
# métriques, règles d'alerte et contact points à la recréation des pods.
# La StorageClass dépend de l'infrastructure (local-path sur k3s, provisionneur
# défini par l'équipe sur un cluster kubeadm/RKE2).
PROM_STORAGE_BLOCK=""
GRAFANA_PERSIST_BLOCK=""
if [[ "${PERSISTENCE_ENABLED}" == "oui" ]]; then
  if ! kubectl get storageclass 2>/dev/null | grep -q "(default)"; then
    warn "Aucune StorageClass par défaut : les volumes resteront en Pending."
  fi
  warn "Stockage persistant : si Prometheus existe déjà, son pod sera recréé (l'historique actuel est perdu une dernière fois)."
  printf -v PROM_STORAGE_BLOCK '%s\n' \
    "    storageSpec:" \
    "      volumeClaimTemplate:" \
    "        spec:" \
    "          accessModes: [\"ReadWriteOnce\"]" \
    "          resources:" \
    "            requests:" \
    "              storage: ${PROM_STORAGE_SIZE}"
  printf -v GRAFANA_PERSIST_BLOCK '%s\n' \
    "  persistence:" \
    "    enabled: true" \
    "    size: ${GRAFANA_STORAGE_SIZE}"
fi

step "Génération de ${K8S_DIR}/values-monitoring.yaml"
cat > "${K8S_DIR}/values-monitoring.yaml" <<EOF
# Fichier généré par scripts/30_monitoring.sh.
# Configuration P5 isolée de kube-prometheus-stack. En mode existing, la release
# et le namespace sont dédiés à P5 ; l’opérateur crée néanmoins quelques RBAC/CRD
# cluster-scoped et nécessite donc une autorisation de l’administrateur du cluster.

alertmanager:
  enabled: ${AM_ENABLED}

grafana:
  defaultDashboardsTimezone: browser   # affichage à l'heure de ton navigateur
  admin:
    existingSecret: grafana-admin      # mot de passe lu dans le Secret : rien ici
    userKey: admin-user
    passwordKey: admin-password
${SMTP_ENV_BLOCK}
  sidecar:
    dashboards:
      searchNamespace: ${MONITORING_NAMESPACE}
      folderAnnotation: grafana_folder
      provider:
        allowUiUpdates: true
        foldersFromFilesStructure: true
  extraConfigmapMounts:
    - name: p5-home-dashboard
      mountPath: /var/lib/grafana/dashboards/p5-home
      configMap: p5-dashboard-kubernetes-overview
      readOnly: true
  grafana.ini:
    users:
      default_theme: dark
    dashboards:
      default_home_dashboard_path: /var/lib/grafana/dashboards/p5-home/p5-kubernetes-overview.json
${SMTP_INI_BLOCK}
${GRAFANA_PERSIST_BLOCK}
prometheus:
  prometheusSpec:
    enableRemoteWriteReceiver: true    # active le récepteur Remote Write Prometheus pour k6
    retention: ${PROM_RETENTION}       # durée de conservation des métriques
    resources:
      requests: {cpu: ${PROM_CPU_REQUEST}, memory: ${PROM_MEM_REQUEST}}
      limits:   {memory: ${PROM_MEM_LIMIT}}
${PROM_STORAGE_BLOCK}

# Ces endpoints de control-plane ne sont pas forcément exposés aux pods :
# kubeadm les lie souvent à localhost et k3s les embarque dans son processus.
# Ils restent désactivés pour éviter les fausses alertes « target down ».
# Les métriques des pods, kubelet/cAdvisor et kube-state-metrics restent actives.
kubeEtcd:              {enabled: false}
kubeScheduler:         {enabled: false}
kubeControllerManager: {enabled: false}
kubeProxy:             {enabled: false}
EOF
ok "Fichier de valeurs généré."

# --- 5. Installation Helm ----------------------------------------------------
step "Installation de kube-prometheus-stack (2 à 5 minutes)"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

# « upgrade --install » : installe la première fois, met à jour ensuite.
# --wait : rend la main quand les pods sont prêts (ou après 10 min).
# La release existe-t-elle déjà ? (sert plus bas à décider d'un redémarrage de Grafana)
RELEASE_EXISTED=0
if helm -n "${MONITORING_NAMESPACE}" status "${RELEASE}" >/dev/null 2>&1; then RELEASE_EXISTED=1; fi

helm upgrade --install "${RELEASE}" prometheus-community/kube-prometheus-stack \
  -n "${MONITORING_NAMESPACE}" -f "${K8S_DIR}/values-monitoring.yaml" "${HELM_EXTRA[@]}" \
  --wait --timeout 10m \
  || die "Installation Helm échouée ou trop lente. Vérifie la mémoire (free -h) et : kubectl -n ${MONITORING_NAMESPACE} get pods"
ok "Prometheus et Grafana installés."

# --- 6. Métriques de l'appli et dashboard provisionné -----------------------
step "ServiceMonitor : Prometheus collecte /metrics de l'appli"
APP_NS_OWNER="$(kubectl -n "${APP_NAMESPACE}" get configmap p5-project-ownership \
  -o jsonpath='{.data.owner}' 2>/dev/null || true)"
if [[ "${APP_NS_OWNER}" == "p5-lab" ]]; then
  # Le label « release: p5-kps » est celui que la release P5 sélectionne
  # par défaut : sans lui, Prometheus ignorerait ce ServiceMonitor.
  kubectl apply -f - <<SERVICEMONITOR
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: ${APP_NAME}
  namespace: ${APP_NAMESPACE}
  labels:
    release: ${RELEASE}
spec:
  selector:
    matchLabels:
      app: ${APP_NAME}            # le Service de l'appli porte ce label
  namespaceSelector:
    matchNames: [${APP_NAMESPACE}]
  endpoints:
    - port: http                  # nom du port du Service
      path: /metrics
      interval: ${APP_SCRAPE_INTERVAL}   # plus fin que les 30 s par défaut : utile pour la latence
SERVICEMONITOR
  ok "ServiceMonitor créé dans ${APP_NAMESPACE}."
else
  warn "Namespace ${APP_NAMESPACE} absent ou non marqué comme appartenant à P5 : aucun ServiceMonitor ne sera créé dedans afin de protéger les autres pôles. Lance d'abord l'étape « app » dans le namespace dédié P5."
fi

step "Dashboards Grafana provisionnés"
ok "Kubernetes Overview, Kubernetes Resources, MLOps / Inference Monitoring, Benchmark Monitoring et Infrastructure Overview sont déclarés dans P5 - Observabilité."
info "Le dashboard d'accueil reste « P5 - Kubernetes Overview »."
info "Le récepteur Prometheus Remote Write est activé pour les métriques k6 de lab-load."

# --- 6b. Prise en compte des alertes ------------------------------------------
# Grafana ne lit ses fichiers de provisioning qu'à son démarrage. À la 1re installation
# il démarre déjà avec eux ; sur une installation existante, on le redémarre si les
# alertes (ou le mot de passe SMTP) ont changé. L'empreinte des alertes est mémorisée
# dans un ConfigMap pour ne pas redémarrer à chaque exécution.
if [[ -f "${K8S_DIR}/values-alerting.yaml" ]]; then
  CURRENT_HASH="$(sha256sum "${K8S_DIR}/values-alerting.yaml" | cut -d' ' -f1)"
  STORED_HASH="$(kubectl -n "${MONITORING_NAMESPACE}" get configmap p5-alerting-state \
    -o jsonpath='{.data.hash}' 2>/dev/null || true)"
  if [[ "${RELEASE_EXISTED}" == "1" && ( "${CURRENT_HASH}" != "${STORED_HASH}" || "${GRAFANA_RESTART_NEEDED}" == "1" ) ]]; then
    step "Redémarrage de Grafana pour charger les alertes"
    kubectl -n "${MONITORING_NAMESPACE}" rollout restart "deploy/${RELEASE}-grafana"
    kubectl -n "${MONITORING_NAMESPACE}" rollout status "deploy/${RELEASE}-grafana" --timeout=180s \
      || warn "Grafana met du temps à redémarrer (voir : kubectl -n ${MONITORING_NAMESPACE} get pods)."
  else
    info "Alertes inchangées (ou première installation) : pas de redémarrage de Grafana."
  fi
  kubectl -n "${MONITORING_NAMESPACE}" create configmap p5-alerting-state \
    --from-literal=hash="${CURRENT_HASH}" --dry-run=client -o yaml | kubectl apply -f -
fi

# --- 7. Port-forward permanents (services systemd) -------------------------
step "Installation des services port-forward (mode Kubernetes : ${K8S_EFFECTIVE_MODE})"
# Un simple « nohup ... & » meurt au redémarrage de la VM ou si la connexion au
# pod saute. Un service systemd, lui :
#   - démarre tout seul au boot de la VM ;
#   - est relancé automatiquement (Restart=always) s'il s'arrête, y compris
#     tant que les pods ne sont pas encore prêts après un redémarrage.
KUBECTL_BIN="$(command -v kubectl)"
RUN_USER="$(id -un)"

# install_pf_service <nom> <service k8s> <port local> <port du service>
install_pf_service() {
  local name="$1" svc="$2" local_port="$3" svc_port="$4"
  sudo tee "/etc/systemd/system/${name}.service" >/dev/null <<UNIT
[Unit]
Description=Port-forward ${svc} (lab P5)
After=network-online.target
Wants=network-online.target

[Service]
User=${RUN_USER}
Environment=KUBECONFIG=${HOME}/.kube/config
# --address 0.0.0.0 : accessible depuis ton hôte, pas seulement depuis la VM
ExecStart=${KUBECTL_BIN} -n ${MONITORING_NAMESPACE} port-forward --address 0.0.0.0 svc/${svc} ${local_port}:${svc_port}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
}

# On arrête UNIQUEMENT les unités P5 déjà connues. Ne jamais tuer tous les
# kubectl port-forward du serveur : les autres pôles peuvent en utiliser.
sudo systemctl stop p5-pf-grafana p5-pf-prometheus >/dev/null 2>&1 || true

assert_local_port_free() {
  local port="$1" listener=""
  if command -v ss >/dev/null 2>&1; then
    listener="$(sudo ss -H -ltn "sport = :${port}" 2>/dev/null || true)"
  fi
  [[ -z "${listener}" ]] || die "Le port local ${port} est déjà écouté par un autre processus : ${listener}
    Le projet ne va pas arrêter ce processus. Choisis un autre GRAFANA_PORT/PROM_PORT dans config.env."
}
assert_local_port_free "${GRAFANA_PORT}"
assert_local_port_free "${PROM_PORT}"

install_pf_service "p5-pf-grafana"    "${RELEASE}-grafana"                         "${GRAFANA_PORT}" 80
install_pf_service "p5-pf-prometheus" "${RELEASE}-kube-prometheus-stack-prometheus" "${PROM_PORT}"    9090

sudo systemctl daemon-reload
# enable --now : démarre tout de suite ET à chaque démarrage de la VM
sudo systemctl enable --now p5-pf-grafana p5-pf-prometheus >/dev/null 2>&1
sudo systemctl restart p5-pf-grafana p5-pf-prometheus   # prend en compte une config modifiée
sleep 3

for unit in p5-pf-grafana p5-pf-prometheus; do
  if systemctl is-active --quiet "${unit}"; then
    ok "${unit} actif."
  else
    warn "${unit} inactif : voir « sudo journalctl -u ${unit} -n 20 »."
  fi
done

# --- 8. Page d'accueil Grafana -----------------------------------------------
# default_home_dashboard_path sert de repli au niveau instance. Les préférences
# d'organisation et de l'administrateur sont aussi définies pour que l'accueil
# pointe immédiatement vers ce dashboard. Les préférences d'un utilisateur
# explicitement personnalisées restent prioritaires sur celles de l'organisation.
step "Configuration de la page d'accueil Grafana"
GRAFANA_PASS="$(kubectl -n "${MONITORING_NAMESPACE}" get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | base64 -d)"
grafana_dashboard_ready() {
  local payload
  payload="$(curl -fsS -m 10 -u "admin:${GRAFANA_PASS}" \
    "http://localhost:${GRAFANA_PORT}/api/dashboards/uid/p5-k8s-overview")" || return 1
  python3 -c 'import json,sys; d=json.load(sys.stdin).get("dashboard",{}); sys.exit(0 if d.get("uid")=="p5-k8s-overview" else 1)' <<<"${payload}"
}
if wait_until "provisionnement du dashboard P5 - Kubernetes Overview" 180 grafana_dashboard_ready; then
  HOME_PREF='{"homeDashboardUID":"p5-k8s-overview"}'
  if curl -fsS -m 15 -u "admin:${GRAFANA_PASS}" -X PATCH \
      -H 'Content-Type: application/json' --data-binary "${HOME_PREF}" \
      "http://localhost:${GRAFANA_PORT}/api/org/preferences" >/dev/null \
    && curl -fsS -m 15 -u "admin:${GRAFANA_PASS}" -X PATCH \
      -H 'Content-Type: application/json' --data-binary "${HOME_PREF}" \
      "http://localhost:${GRAFANA_PORT}/api/user/preferences" >/dev/null; then
    ok "Page d'accueil Grafana définie sur « P5 - Kubernetes Overview »."
  else
    warn "Le dashboard existe, mais Grafana n'a pas accepté la préférence d'accueil (vérifie l'API /api/org/preferences)."
  fi
else
  warn "Le dashboard n'est pas encore visible dans l'API Grafana ; la configuration default_home_dashboard_path reste en place."
fi

step "Étape 30 terminée"
info "Cluster Kubernetes utilisé : ${K8S_EFFECTIVE_MODE}"
if [[ "${MAILPIT_READY:-0}" == "1" ]]; then
  info "Courriels de test (Mailpit) : http://<IP de lab-k8s>:${MAILPIT_NODE_PORT}"
elif [[ "${MAILPIT_ENABLED}" == "oui" ]]; then
  warn "Mailpit n'est pas disponible ; Prometheus/Grafana ont été déployés indépendamment."
fi
info "Mot de passe Grafana (identifiant : admin) :"
info "  kubectl -n ${MONITORING_NAMESPACE} get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo"

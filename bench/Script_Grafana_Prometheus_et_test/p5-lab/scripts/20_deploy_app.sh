#!/usr/bin/env bash
# =============================================================================
# scripts/20_deploy_app.sh : appli témoin                    [S'EXÉCUTE SUR LAB-K8S]
#
# Étape 4 du guide. Ce script :
#   1. copie le code de l'appli dans ~/p5/app ;
#   2. construit l'image de l'appli ;
#   3. k3s : importe l'image dans containerd local ; cluster existant : pousse
#      l'image vers un registre accessible par tous les nœuds ;
#   4. génère ~/p5/k8s/app.yaml (Namespace, Deployment, Service, HPA) ;
#   5. applique le manifeste et teste l'API d'inférence.
#
# Remarque : si le déploiement existe déjà, il est redémarré après l'application
# du manifeste, pour que le pod utilise l'image qui vient d'être reconstruite
# (même tag d'image).
# =============================================================================
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT_DIR}/lib/common.sh"
load_config
export KUBECONFIG="${HOME}/.kube/config"
K8S_EFFECTIVE_MODE="$(load_k8s_mode)"
APP_IMAGE_REGISTRY="${APP_IMAGE_REGISTRY:-}"
APP_IMAGE_PULL_SECRET="${APP_IMAGE_PULL_SECRET:-}"

APP_DIR="${HOME}/p5/app"
K8S_DIR="${HOME}/p5/k8s"
LOCAL_IMAGE="${APP_NAME}:${IMAGE_TAG}"
IMAGE="${LOCAL_IMAGE}"
IMAGE_PULL_POLICY="Never"
IMAGE_PULL_SECRET_BLOCK=""

if [[ "${K8S_EFFECTIVE_MODE}" == "existing" ]]; then
  [[ -n "${APP_IMAGE_REGISTRY}" ]] || die "Le cluster Kubernetes existant nécessite un registre d'images partagé pour que tous les nœuds puissent récupérer l'application. Renseigne APP_IMAGE_REGISTRY dans config.env (ex. registry.example.org/p5), puis relance ./install.sh --only app. Aucun Deployment n'a été appliqué."
  IMAGE="${APP_IMAGE_REGISTRY%/}/${APP_NAME}:${IMAGE_TAG}"
  IMAGE_PULL_POLICY="Always"
fi

if [[ -n "${APP_IMAGE_PULL_SECRET}" ]]; then
  IMAGE_PULL_SECRET_BLOCK="      imagePullSecrets:
        - name: ${APP_IMAGE_PULL_SECRET}"
fi

# --- 1. Code de l'appli ------------------------------------------------------
step "Copie du code de l'appli dans ${APP_DIR}"
mkdir -p "${APP_DIR}" "${K8S_DIR}"
cp -r "${ROOT_DIR}/app/." "${APP_DIR}/"
ok "Fichiers copiés."

# --- 2. Construction / distribution de l'image ------------------------------
if [[ "${K8S_EFFECTIVE_MODE}" == "k3s" ]]; then
  step "Construction de l'image locale ${IMAGE}"
  if ! command -v docker >/dev/null 2>&1; then
    die "Docker est requis en mode k3s. Relance ./install.sh --only base pour installer le constructeur."
  fi
  sudo docker build -t "${IMAGE}" "${APP_DIR}"

  step "Import de l'image dans le containerd k3s local"
  sudo docker save "${IMAGE}" | sudo k3s ctr images import -
  ok "Image importée dans le containerd k3s."
else
  step "Construction et publication de l'image vers le registre partagé"
  info "Image publiée : ${IMAGE}"
  info "Le registre doit être joignable depuis tous les nœuds Kubernetes."
  if command -v podman >/dev/null 2>&1; then
    podman build -t "${IMAGE}" "${APP_DIR}"
    podman push "${IMAGE}" || die "Publication vers ${APP_IMAGE_REGISTRY} impossible. Vérifie le registre, le certificat TLS et l'authentification avec 'podman login ${APP_IMAGE_REGISTRY%%/*}'."
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker build -t "${IMAGE}" "${APP_DIR}"
    docker push "${IMAGE}" || die "Publication Docker impossible. Vérifie l'authentification avec 'docker login ${APP_IMAGE_REGISTRY%%/*}' et l'accès au registre depuis le control-plane."
  elif command -v docker >/dev/null 2>&1 && sudo -n docker info >/dev/null 2>&1; then
    sudo env DOCKER_CONFIG="${HOME}/.docker" docker build -t "${IMAGE}" "${APP_DIR}"
    sudo env DOCKER_CONFIG="${HOME}/.docker" docker push "${IMAGE}"       || die "Publication Docker impossible. Vérifie l'authentification Docker (DOCKER_CONFIG=${HOME}/.docker) et l'accès au registre."
  else
    die "Aucun moteur Docker/Podman utilisable. Relance ./install.sh --only base pour installer Podman sans modifier containerd/Kubernetes."
  fi
  ok "Image publiée. Les nœuds la téléchargeront depuis le registre."
fi

# --- 4. Manifeste Kubernetes -------------------------------------------------
step "Génération du manifeste ${K8S_DIR}/app.yaml"
# Heredoc SANS guillemets autour de EOF : les ${VARIABLES} sont remplacées
# par les valeurs de config.env.
cat > "${K8S_DIR}/app.yaml" <<EOF
# Fichier généré par scripts/20_deploy_app.sh : ne pas éditer à la main,
# modifier config.env puis relancer install.sh.

# Namespace dédié (K8S-2) : regroupe et isole les objets de l'appli
apiVersion: v1
kind: Namespace
metadata:
  name: ${APP_NAMESPACE}
---
# Deployment : fait tourner le pod, avec requests/limits
# (nécessaires pour B3 et pour que le HPA calcule un pourcentage)
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${APP_NAME}
  namespace: ${APP_NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels: {app: ${APP_NAME}}
  template:
    metadata:
      labels: {app: ${APP_NAME}}
    spec:
${IMAGE_PULL_SECRET_BLOCK}
      containers:
        - name: server
          image: ${IMAGE}
          imagePullPolicy: ${IMAGE_PULL_POLICY}
          env:
            - name: MODEL_NAME             # définit la route /v1/models/<nom>:predict
              value: "${APP_NAME}"
          ports:
            - containerPort: 8080
          resources:
            requests: {cpu: "${CPU_REQUEST}", memory: "${MEM_REQUEST}"}
            limits:   {cpu: "${CPU_LIMIT}",   memory: "${MEM_LIMIT}"}
          readinessProbe:                  # trafic envoyé seulement si l'appli répond
            httpGet: {path: /healthz, port: 8080}
            initialDelaySeconds: 3
---
# Service NodePort : rend l'appli joignable depuis lab-load
apiVersion: v1
kind: Service
metadata:
  name: ${APP_NAME}
  namespace: ${APP_NAMESPACE}
  labels: {app: ${APP_NAME}}      # sélectionné par le ServiceMonitor de Prometheus
spec:
  type: NodePort
  selector: {app: ${APP_NAME}}
  ports:
    - name: http                  # port nommé : requis par le ServiceMonitor
      port: 80
      targetPort: 8080
      nodePort: ${NODE_PORT}
---
# HPA : ajoute des réplicas quand le CPU moyen dépasse ${HPA_CPU_TARGET} % de la request
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: ${APP_NAME}
  namespace: ${APP_NAMESPACE}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: ${APP_NAME}
  minReplicas: ${HPA_MIN}
  maxReplicas: ${HPA_MAX}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target: {type: Utilization, averageUtilization: ${HPA_CPU_TARGET}}
EOF
ok "Manifeste généré."

# --- 5. Déploiement et test --------------------------------------------------
step "Déploiement dans le namespace ${APP_NAMESPACE}"
if [[ "${APP_NAMESPACE}" == "${MONITORING_NAMESPACE:-}" ]]; then
  die "APP_NAMESPACE et MONITORING_NAMESPACE doivent être distincts."
fi
# En cluster existant, refuser de s'approprier un namespace qui contient déjà
# des ressources d'un autre pôle. Le marqueur permet les réinstallations P5.
ensure_p5_namespace "${APP_NAMESPACE}" "application"
# Le NodePort est unique dans tout le cluster : ne jamais écraser celui d'un autre pôle.
require_nodeport_free "${NODE_PORT}" "${APP_NAMESPACE}" "${APP_NAME}"

# Un déploiement déjà présent garde son ancien pod : on le redémarrera après apply.
DEPLOY_EXISTED=0
if kubectl -n "${APP_NAMESPACE}" get "deploy/${APP_NAME}" >/dev/null 2>&1; then
  DEPLOY_EXISTED=1
fi
kubectl apply -f "${K8S_DIR}/app.yaml"
if (( DEPLOY_EXISTED == 1 )); then
  info "Déploiement existant : redémarrage pour utiliser la nouvelle image."
  kubectl -n "${APP_NAMESPACE}" rollout restart "deploy/${APP_NAME}"
fi
kubectl -n "${APP_NAMESPACE}" rollout status "deploy/${APP_NAME}" --timeout=240s \
  || die "Le pod n'est pas prêt (voir : kubectl -n ${APP_NAMESPACE} describe pod)."

step "Test d'inférence (requête de l'Annexe B du sujet)"
URL_LOCAL="http://localhost:${NODE_PORT}/v1/models/${APP_NAME}:predict"
PAYLOAD='{"instances": [[8.3252, 41.0, 6.98, 1.02, 322.0, 2.55, 37.88, -122.23]]}'
SUCCESS=0
for attempt in $(seq 1 10); do
  RESPONSE="$(curl -s -m 10 -X POST "${URL_LOCAL}" \
    -H 'Content-Type: application/json' -d "${PAYLOAD}" || true)"
  if grep -q '"predictions"' <<<"${RESPONSE}"; then
    SUCCESS=1; break
  fi
  info "Tentative ${attempt}/10 sans réponse valide, nouvel essai dans 3 s..."
  sleep 3
done
(( SUCCESS == 1 )) || die "L'API ne répond pas correctement. Dernière réponse : ${RESPONSE:-<vide>}"
ok "Réponse : ${RESPONSE}"

step "Étape 20 terminée"
kubectl -n "${APP_NAMESPACE}" get pods,svc,hpa
info "Le HPA peut afficher <unknown>/${HPA_CPU_TARGET}% pendant ~1 minute : c'est normal."

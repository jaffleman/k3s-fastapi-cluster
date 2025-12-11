#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# deploy.sh — Sprint 1: k3s + 2 pods (FastAPI privé DockerHub + PostgreSQL)
# Namespace imposé: 'standard'
#
# Usage:
#   ./deploy.sh [--reset] [--reinstall] \
#              [--config deploy.json] \
#              [--dockerhub-username USER] [--dockerhub-token TOKEN] \
#              [--image docker.io/<user>/<repo>:<tag>]
#
# Exemple:
#   ./deploy.sh --dockerhub-username seb --dockerhub-token **** \
#               --image docker.io/sebastien/fastapi:latest
# ----------------------------------------------------------------------------
set -euo pipefail

CONFIG_FILE="deploy.json"
RESET="false"
REINSTALL="false"
DOCKERHUB_USER=""
DOCKERHUB_TOKEN=""
FASTAPI_IMAGE_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG_FILE=${2:-deploy.json}; shift 2;;
    --reset) RESET="true"; shift 1;;
    --reinstall) REINSTALL="true"; shift 1;;
    --dockerhub-username) DOCKERHUB_USER=${2:-}; shift 2;;
    --dockerhub-token) DOCKERHUB_TOKEN=${2:-}; shift 2;;
    --image) FASTAPI_IMAGE_OVERRIDE=${2:-}; shift 2;;
    *) shift 1;;
  esac
done

log() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn(){ echo -e "\033[1;33m[WARN]\033[0m $*"; }
err() { echo -e "\033[1;31m[ERROR]\033[0m $*"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || { err "Commande manquante: $1"; exit 1; }; }
try_install_cmd(){ local c=$1; shift || true; command -v "$c" >/dev/null 2>&1 && return 0; if command -v apt-get >/dev/null 2>&1; then sudo apt-get update -y && sudo apt-get install -y "$c" || true; elif command -v dnf >/dev/null 2>&1; then sudo dnf install -y "$c" || true; elif command -v yum >/dev/null 2>&1; then sudo yum install -y "$c" || true; else warn "Installez $c manuellement"; fi }

reset_k3s(){
  log "Reset k3s..."
  [ -x "/usr/local/bin/k3s-killall.sh" ] && sudo /usr/local/bin/k3s-killall.sh || true
  [ -x "/usr/local/bin/k3s-uninstall.sh" ] && sudo /usr/local/bin/k3s-uninstall.sh || warn "k3s-uninstall.sh absent"
}
install_k3s(){
  [ "$REINSTALL" = "true" ] && reset_k3s || true
  if ! systemctl is-active --quiet k3s; then
    log "Installation k3s..."
    curl -sfL https://get.k3s.io | sudo sh -s - --write-kubeconfig-mode 644
  else
    log "k3s déjà actif"
  fi
  mkdir -p "$HOME/.kube" && sudo k3s kubectl config view --raw > "$HOME/.kube/config" && chmod 600 "$HOME/.kube/config"
  export KUBECONFIG="$HOME/.kube/config"
}
install_helm(){
  if [ "$REINSTALL" = "true" ] && command -v helm >/dev/null 2>&1; then sudo rm -f "$(command -v helm)" || true; fi
  if ! command -v helm >/dev/null 2>&1; then
    log "Installation Helm..."
    curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4
    chmod 700 get_helm.sh && sudo ./get_helm.sh
  else
    log "Helm déjà installé"
  fi
}

load_config(){
  require_cmd jq || { try_install_cmd jq; require_cmd jq; }
  export NAMESPACE=$(jq -r '.namespace' "$CONFIG_FILE")
  export FASTAPI_IMAGE=$(jq -r '.fastapi.image' "$CONFIG_FILE")
  export FASTAPI_REPLICAS=$(jq -r '.fastapi.replicas' "$CONFIG_FILE")
  export FASTAPI_PORT=$(jq -r '.fastapi.containerPort' "$CONFIG_FILE")
  export PG_USER=$(jq -r '.postgres.username' "$CONFIG_FILE")
  export PG_PASSWORD=$(jq -r '.postgres.password' "$CONFIG_FILE")
  export PG_DB=$(jq -r '.postgres.database' "$CONFIG_FILE")
  export PG_STORAGE_SIZE=$(jq -r '.postgres.storageSize' "$CONFIG_FILE")
  export PG_STORAGECLASS=$(jq -r '.postgres.storageClassName' "$CONFIG_FILE")
  export PG_IMAGE=$(jq -r '.postgres.image' "$CONFIG_FILE")

  [ -n "$FASTAPI_IMAGE_OVERRIDE" ] && FASTAPI_IMAGE="$FASTAPI_IMAGE_OVERRIDE"
  export DATABASE_URL="postgresql://${PG_USER}:${PG_PASSWORD}@postgres.${NAMESPACE}.svc.cluster.local:5432/${PG_DB}"
}

create_ns(){
  require_cmd kubectl || alias kubectl='k3s kubectl'
  log "Création namespace $NAMESPACE..."
  envsubst < templates/namespace.yaml | kubectl apply -f -
}

create_dockerhub_secret(){
  if [ -n "$DOCKERHUB_USER" ] && [ -n "$DOCKERHUB_TOKEN" ]; then
    log "Création/maj du Secret imagePull (Docker Hub privé)..."
    kubectl -n "$NAMESPACE" create secret docker-registry dockerhub-cred \
      --docker-server=https://index.docker.io/v1/ \
      --docker-username="$DOCKERHUB_USER" \
      --docker-password="$DOCKERHUB_TOKEN" \
      --dry-run=client -o yaml | kubectl apply -f -
  else
    warn "Aucun identifiant Docker Hub fourni: --dockerhub-username / --dockerhub-token"
  fi
}

render_templates(){
  try_install_cmd envsubst || true
  for tpl in templates/*.yaml; do
    out="rendered/$(basename "$tpl")"
    envsubst < "$tpl" > "$out"
    log "Généré: $out"
  done
}

apply_manifests(){
  log "Déploiement PostgreSQL..."
  kubectl apply -f rendered/postgres-secret.yaml
  kubectl apply -f rendered/postgres-service.yaml
  kubectl apply -f rendered/postgres-statefulset.yaml

  log "Déploiement FastAPI..."
  kubectl apply -f rendered/fastapi-deployment.yaml
  kubectl apply -f rendered/fastapi-service.yaml

  kubectl -n "$NAMESPACE" rollout status deployment/fastapi --timeout=120s || true
  kubectl -n "$NAMESPACE" rollout status statefulset/postgres --timeout=120s || true
  kubectl -n "$NAMESPACE" get all
}

main(){
  [ "$RESET" = "true" ] && reset_k3s
  install_k3s
  install_helm
  load_config
  mkdir -p rendered
  create_ns
  create_dockerhub_secret
  render_templates
  apply_manifests
  cat <<EOF
------------------------------------------------------------------------------
Pour image privée Docker Hub:
  ./deploy.sh --dockerhub-username <user> --dockerhub-token <token> --image docker.io/<user>/<repo>:<tag>
Les pods utiliseront imagePullSecrets: dockerhub-cred pour l'authentification.
------------------------------------------------------------------------------
EOF
}

main "$@"

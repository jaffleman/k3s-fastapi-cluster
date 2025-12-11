#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# deploy.sh — Sprint 1: k3s + 2 pods (FastAPI + PostgreSQL) dans le namespace 'standard'
# Auteur: Sébastien MATHURIN & Copilot
# Objectif: Installation/Reset de k3s + Helm (feature 1), puis déploiement via YAML
#           de 2 pods qui communiquent (feature 2).
#
# Usage:
#   ./deploy.sh [--reset] [--reinstall] [--config deploy.json]
#
#   --reset       : Arrête et désinstalle proprement k3s (perte des données locales PV).
#   --reinstall   : Force une réinstallation de k3s et Helm même s'ils sont déjà présents.
#   --config FILE : Chemin vers le fichier de configuration JSON (par défaut: deploy.json).
#
# Pré-requis:
#   - Bash, curl, sudo
#   - jq (pour lire deploy.json) et envsubst (pour templater YAML). Le script tentera de les installer.
#   - Accès root/sudo pour installer k3s et helm.
# ----------------------------------------------------------------------------
set -euo pipefail

CONFIG_FILE="deploy.json"
RESET="false"
REINSTALL="false"

for arg in "$@"; do
  case "$arg" in
    --config)
      CONFIG_FILE=${2:-deploy.json}
      shift 2
      ;;
    --reset)
      RESET="true"; shift 1 ;;
    --reinstall)
      REINSTALL="true"; shift 1 ;;
    *)
      # ignore unknown for simplicity
      ;;
  esac
done

# ---- Utilities --------------------------------------------------------------
log() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn(){ echo -e "\033[1;33m[WARN]\033[0m $*"; }
err() { echo -e "\033[1;31m[ERROR]\033[0m $*"; }

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    err "Commande manquante: $1"; return 1
  fi
}

try_install_cmd() {
  local cmd=$1; shift || true
  if command -v "$cmd" >/dev/null 2>&1; then return 0; fi
  warn "Installation de $cmd... (apt/yum/dnf)"
  if command -v apt-get >/dev/null 2>&1; then
    sudo apt-get update -y && sudo apt-get install -y "$cmd" || true
  elif command -v dnf >/dev/null 2>&1; then
    sudo dnf install -y "$cmd" || true
  elif command -v yum >/dev/null 2>&1; then
    sudo yum install -y "$cmd" || true
  else
    warn "Gestionnaire de paquets non détecté. Merci d'installer $cmd manuellement."
  fi
}

# ---- Feature 1: Installation / Reset --------------------------------------
reset_k3s(){
  log "Reset: Arrêt et désinstallation de k3s..."
  if [ -x "/usr/local/bin/k3s-killall.sh" ]; then
    sudo /usr/local/bin/k3s-killall.sh || true
  fi
  if [ -x "/usr/local/bin/k3s-uninstall.sh" ]; then
    sudo /usr/local/bin/k3s-uninstall.sh || true
  else
    warn "Script d'uninstall k3s absent. Peut-être k3s n'est pas installé."
  fi
}

install_k3s(){
  if [ "$REINSTALL" = "true" ]; then
    reset_k3s || true
  fi
  if systemctl is-active --quiet k3s; then
    log "k3s déjà actif."
  else
    log "Installation de k3s via script officiel..."
    # --write-kubeconfig-mode 644 permet d'accéder au kubeconfig sans root si nécessaire
    curl -sfL https://get.k3s.io | sudo sh -s - --write-kubeconfig-mode 644
  fi
  # Préparer un kubeconfig utilisable par l'utilisateur courant (~/.kube/config)
  mkdir -p "$HOME/.kube"
  if command -v k3s >/dev/null 2>&1; then
    sudo k3s kubectl config view --raw > "$HOME/.kube/config"
    chmod 600 "$HOME/.kube/config"
  else
    warn "Commande k3s introuvable, tentative d'utilisation de kubectl système"
  fi
  export KUBECONFIG="$HOME/.kube/config"
}

install_helm(){
  if [ "$REINSTALL" = "true" ]; then
    if command -v helm >/dev/null 2>&1; then
      warn "Réinstallation de Helm demandée. Suppression binaire..."
      sudo rm -f "$(command -v helm)" || true
    fi
  fi
  if command -v helm >/dev/null 2>&1; then
    log "Helm déjà installé."
  else
    log "Installation de Helm via script officiel..."
    curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4
    chmod 700 get_helm.sh
    sudo ./get_helm.sh
  fi
}

# ---- Feature 2: Lecture config + templating + déploiement ------------------
load_config(){
  if [ ! -f "$CONFIG_FILE" ]; then
    err "Fichier de configuration $CONFIG_FILE introuvable"; exit 1
  fi
  try_install_cmd jq || true
  require_cmd jq || { err "jq est requis pour lire $CONFIG_FILE"; exit 1; }

  export NAMESPACE=$(jq -r '.namespace' "$CONFIG_FILE")
  export FASTAPI_IMAGE=$(jq -r '.fastapi.image' "$CONFIG_FILE")
  export FASTAPI_REPLICAS=$(jq -r '.fastapi.replicas' "$CONFIG_FILE")
  export FASTAPI_PORT=$(jq -r '.fastapi.containerPort' "$CONFIG_FILE")
  export FASTAPI_GIT_REPO=$(jq -r '.fastapi.git_repo' "$CONFIG_FILE")
  export FASTAPI_GIT_REF=$(jq -r '.fastapi.git_ref' "$CONFIG_FILE")

  export PG_USER=$(jq -r '.postgres.username' "$CONFIG_FILE")
  export PG_PASSWORD=$(jq -r '.postgres.password' "$CONFIG_FILE")
  export PG_DB=$(jq -r '.postgres.database' "$CONFIG_FILE")
  export PG_STORAGE_SIZE=$(jq -r '.postgres.storageSize' "$CONFIG_FILE")
  export PG_STORAGECLASS=$(jq -r '.postgres.storageClassName' "$CONFIG_FILE")
  export PG_IMAGE=$(jq -r '.postgres.image' "$CONFIG_FILE")

  # URL de connexion Postgres pour FastAPI (DSN)
  export DATABASE_URL="postgresql://${PG_USER}:${PG_PASSWORD}@postgres.${NAMESPACE}.svc.cluster.local:5432/${PG_DB}"
}

render_templates(){
  try_install_cmd envsubst || true
  if ! command -v envsubst >/dev/null 2>&1; then
    warn "envsubst indisponible: remplacement via sed (basique)."
    SED_MODE=1
  else
    SED_MODE=0
  fi

  for tpl in templates/*.yaml; do
    out="rendered/$(basename "$tpl")"
    if [ "$SED_MODE" -eq 0 ]; then
      envsubst < "$tpl" > "$out"
    else
      # Remplacement simple pour nos variables principales
      sed -e "s|\${NAMESPACE}|$NAMESPACE|g" \
          -e "s|\${FASTAPI_IMAGE}|$FASTAPI_IMAGE|g" \
          -e "s|\${FASTAPI_REPLICAS}|$FASTAPI_REPLICAS|g" \
          -e "s|\${FASTAPI_PORT}|$FASTAPI_PORT|g" \
          -e "s|\${DATABASE_URL}|$DATABASE_URL|g" \
          -e "s|\${PG_USER}|$PG_USER|g" \
          -e "s|\${PG_PASSWORD}|$PG_PASSWORD|g" \
          -e "s|\${PG_DB}|$PG_DB|g" \
          -e "s|\${PG_STORAGE_SIZE}|$PG_STORAGE_SIZE|g" \
          -e "s|\${PG_STORAGECLASS}|$PG_STORAGECLASS|g" \
          -e "s|\${PG_IMAGE}|$PG_IMAGE|g" \
          "$tpl" > "$out"
    fi
    log "Généré: $out"
  done
}

apply_manifests(){
  export KUBECONFIG="$HOME/.kube/config"
  require_cmd kubectl || true
  if ! command -v kubectl >/dev/null 2>&1; then
    # k3s fournit kubectl via 'k3s kubectl'
    alias kubectl='k3s kubectl'
  fi
  log "Création namespace $NAMESPACE si absent..."
  kubectl apply -f rendered/namespace.yaml

  log "Déploiement des objets PostgreSQL..."
  kubectl apply -f rendered/postgres-secret.yaml
  kubectl apply -f rendered/postgres-service.yaml
  kubectl apply -f rendered/postgres-statefulset.yaml

  log "Déploiement de l'application FastAPI..."
  kubectl apply -f rendered/fastapi-deployment.yaml
  kubectl apply -f rendered/fastapi-service.yaml

  log "Attente de disponibilité..."
  kubectl -n "$NAMESPACE" rollout status deployment/fastapi --timeout=120s || true
  kubectl -n "$NAMESPACE" rollout status statefulset/postgres --timeout=120s || true

  log "Ressources dans le namespace $NAMESPACE:"
  kubectl -n "$NAMESPACE" get all
}

main(){
  if [ "$RESET" = "true" ]; then
    reset_k3s
  fi
  install_k3s
  install_helm
  load_config
  render_templates
  apply_manifests
  cat <<EOF
------------------------------------------------------------------------------
Vérifications utiles:
  # Lister les services (ClusterIP) pour confirmer la découverte interne
  kubectl -n $NAMESPACE get svc

  # Tester la connexion depuis un client psql éphémère
  kubectl -n $NAMESPACE run psql-client --rm -it --image=$PG_IMAGE --restart=Never \
    --env=PGHOST=postgres --env=PGUSER=$PG_USER --env=PGPASSWORD=$PG_PASSWORD \
    --env=PGDATABASE=$PG_DB -- psql -h postgres -U $PG_USER -d $PG_DB -c 'SELECT 1;'

  # Voir les logs FastAPI
  kubectl -n $NAMESPACE logs deploy/fastapi -f

  # Retenter un reset complet si besoin
  ./deploy.sh --reset && ./deploy.sh
------------------------------------------------------------------------------
EOF
}

main "$@"

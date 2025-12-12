
#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE="config/deploy.json"
TEMPLATES_DIR="templates"
RENDERED_DIR="rendered"

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "[ERREUR] Fichier de config introuvable: $CONFIG_FILE"; exit 1
fi

# 1) Lire le JSON et exporter pour envsubst
export NAMESPACE=$(jq -r '.namespace' "$CONFIG_FILE")
export EXTERNAL_ACCESS=$(jq -r '.exposed_external_url' "$CONFIG_FILE")

export FASTAPI_IMAGE=$(jq -r '.images.fastapi' "$CONFIG_FILE")
export POSTGRES_IMAGE=$(jq -r '.images.postgres' "$CONFIG_FILE")

export APP_HOST=$(jq -r '.app.host' "$CONFIG_FILE")
export APP_PORT=$(jq -r '.app.port' "$CONFIG_FILE")
export HEALTH_PATH=$(jq -r '.app.healthPath' "$CONFIG_FILE")

export DB_HOST=$(jq -r '.db.host' "$CONFIG_FILE")       # "postgres"
export DB_PORT=$(jq -r '.db.port' "$CONFIG_FILE")       # "5432"
export DB_NAME=$(jq -r '.db.name' "$CONFIG_FILE")
export DB_USER=$(jq -r '.db.user' "$CONFIG_FILE")
export DB_PASSWORD=$(jq -r '.db.password' "$CONFIG_FILE")

export STORAGE_CLASS=$(jq -r '.storage.class' "$CONFIG_FILE")
export STORAGE_SIZE=$(jq -r '.storage.size' "$CONFIG_FILE")

export REPLICAS_FASTAPI=$(jq -r '.replicas.fastapi' "$CONFIG_FILE")
export REPLICAS_POSTGRES=$(jq -r '.replicas.postgres' "$CONFIG_FILE")

export POSTGRES_DATA_PATH=$(jq -r '.path.postgres' "$CONFIG_FILE")
export READINESS_PATH=$(jq -r '.path.fastapi' "$CONFIG_FILE")


# 2) Dossier rendered/ prêt
mkdir -p "$RENDERED_DIR"

# 3) Rendu des templates via envsubst (tous les *.yaml du dossier templates)
for tpl in "$TEMPLATES_DIR"/*.yaml; do
  base="$(basename "$tpl")"
  out="$RENDERED_DIR/$base"
  echo "[INFO] Render $base -> $out"
  envsubst < "$tpl" > "$out"
done

# 4) Créer / assurer le namespace
kubectl get ns "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"

# 5) Appliquer ConfigMap & Secret (fichiers déjà prêts dans standard/)
echo "[INFO] Apply app-config & db-credentials"
kubectl apply -n "$NAMESPACE" -f standard/app-config.yaml
kubectl apply -n "$NAMESPACE" -f standard/db-credentials.yaml

# 6) Appliquer les manifest rendus (ordre: namespace, services, statefulset, deployment)
echo "[INFO] Apply rendered manifests"
# Si tu as un namespace.yaml rendu :
if [[ -f "$RENDERED_DIR/namespace.yaml" ]]; then
  kubectl apply -f "$RENDERED_DIR/namespace.yaml"
else 
  echo "[INFO] No rendered namespace.yaml found, skipping."
fi
kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/ingress.yaml"
kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/postgres-service.yaml"
kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/postgres-secret.yaml"      || true  # si tu tiens encore un secret template
kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/postgres-statefulset.yaml"

kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/fastapi-service.yaml"
kubectl apply -n "$NAMESPACE" -f "$RENDERED_DIR/fastapi-deployment.yaml"

# 7) Attente des rollouts
echo "[INFO] Wait for Postgres & FastAPI rollout"
kubectl -n "$NAMESPACE" rollout status statefulset/postgres --timeout=180s || true
kubectl -n "$NAMESPACE" rollout status deploy/fastapi --timeout=180s || true

echo "[INFO] Pods:"
kubectl -n "$NAMESPACE" get pods -o wide

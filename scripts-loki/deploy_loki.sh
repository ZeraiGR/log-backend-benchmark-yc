#!/usr/bin/env bash
# Run on bench-loki-driver. Installs Loki via Helm onto the MK8S cluster.
# Configures gateway as NodePort 30080 so loadgen/driver VMs can reach
# it directly through the worker-node internal IPs (no LoadBalancer
# needed → saves one public IP and avoids the rate quota).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$PATH:/usr/local/go/bin:$HOME/go/bin"

set -a
# shellcheck disable=SC1090
source "$ROOT/.env.loki"
set +a

: "${K8S_CLUSTER_ID:?}"
: "${LOKI_S3_BUCKET:?}"
: "${LOKI_S3_ACCESS_KEY:?}"
: "${LOKI_S3_SECRET_KEY:?}"

# ---- kubeconfig: template ships from Mac, token refreshed here ----
# The Mac-side helper (scripts-loki/refresh_kubeconfig.sh) generates the
# kubeconfig template (with server URL + CA cert) and ships it to
# ~/.kube/config-loki-template. This script just refreshes the bearer
# token from instance metadata (tokens last ~1h, the template is
# stable for the cluster lifetime).
#
# Pre-requisite: driver SA has role `k8s.cluster-api.cluster-admin`.
mkdir -p ~/.kube
export PATH="$PATH:$HOME/yandex-cloud/bin:/usr/local/go/bin"

[[ -f ~/.kube/config-loki-template ]] \
    || { echo "ERROR: ~/.kube/config-loki-template missing — run scripts-loki/refresh_kubeconfig.sh on the Mac first" >&2; exit 1; }

TOKEN=$(curl -sS -H "Metadata-Flavor:Google" \
        http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token \
        | jq -r .access_token)
[[ -n "$TOKEN" ]] || { echo "ERROR: no IAM token from metadata" >&2; exit 1; }

python3 - "$TOKEN" <<'PY'
import sys, yaml, pathlib
tok = sys.argv[1]
src = pathlib.Path.home() / ".kube/config-loki-template"
dst = pathlib.Path.home() / ".kube/config-loki"
cfg = yaml.safe_load(src.read_text())
for u in cfg["users"]:
    u["user"] = {"token": tok}
dst.write_text(yaml.safe_dump(cfg))
PY
export KUBECONFIG=~/.kube/config-loki
kubectl version --client=true 2>&1 | head -1

echo "==> waiting for MK8S nodes to be Ready"
for i in $(seq 1 60); do
    ready=$(kubectl get nodes -o json 2>/dev/null \
        | jq '[.items[].status.conditions[] | select(.type=="Ready" and .status=="True")] | length')
    [[ "$ready" -ge 3 ]] && break
    sleep 5
done
kubectl get nodes -o wide

# ---- namespace + S3 secret ----------------------------------------
kubectl create namespace bench --dry-run=client -o yaml | kubectl apply -f -

# ---- helm install Loki --------------------------------------------
echo "==> adding Grafana helm repo"
helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

VALUES="$ROOT/loki/values.yaml"
[[ -f "$VALUES" ]] || { echo "ERROR: $VALUES missing" >&2; exit 1; }

echo "==> helm upgrade --install loki"
helm upgrade --install loki grafana/loki --version 7.0.0 -n bench \
    -f "$VALUES" \
    --set "loki.storage.s3.access_key_id=$LOKI_S3_ACCESS_KEY" \
    --set "loki.storage.s3.secret_access_key=$LOKI_S3_SECRET_KEY" \
    --set "loki.storage.bucketNames.chunks=$LOKI_S3_BUCKET" \
    --set "loki.storage.bucketNames.ruler=$LOKI_S3_BUCKET" \
    --set "loki.storage.bucketNames.admin=$LOKI_S3_BUCKET" \
    --set "gateway.service.type=NodePort" \
    --set "gateway.service.nodePort=30080" \
    --wait --timeout 10m

echo "==> waiting for ingester pods Ready"
kubectl -n bench wait --for=condition=Ready pod -l app.kubernetes.io/component=ingester --timeout=5m || true
kubectl -n bench get pods -o wide

# ---- discover a worker node internal IP for the LOKI_GATEWAY -----
WORKER_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
echo "==> first worker internal IP: $WORKER_IP"

# Patch .env.loki with the gateway URL.
sed -i "s|^LOKI_GATEWAY=.*|LOKI_GATEWAY='http://$WORKER_IP:30080'|" "$ROOT/.env.loki"
echo "==> .env.loki updated: LOKI_GATEWAY=http://$WORKER_IP:30080"

# ---- sanity probe -------------------------------------------------
echo "==> probing Loki /ready"
curl -sS --max-time 10 "http://$WORKER_IP:30080/ready" || echo "(not yet ready — gateway routes may take 30-60s after pods become Ready)"
echo

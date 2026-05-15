#!/usr/bin/env bash
# Run on Mac. Generates a kubeconfig template for the Loki MK8S cluster
# (server URL + CA cert) and ships it to the driver as
# ~/.kube/config-loki-template. The driver's deploy_loki.sh then
# injects a fresh IAM token from instance metadata at every invocation.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform-loki"
K8S_ID=$(cd "$TFDIR" && terraform output -raw k8s_cluster_id)
DRIVER_IP=$(cd "$TFDIR" && terraform output -raw driver_external_ip)

for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    [[ -n "$c" && -f "$c" ]] && SSH_KEY="$c" && break
done

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

yc managed-kubernetes cluster get-credentials \
    --id "$K8S_ID" --external \
    --kubeconfig "$TMP/config" --force >/dev/null
echo "kubeconfig generated (template, $(wc -c <"$TMP/config") bytes)"

scp -i "$SSH_KEY" -o StrictHostKeyChecking=no "$TMP/config" \
    "ubuntu@$DRIVER_IP:/home/ubuntu/.kube/config-loki-template"
echo "shipped to ubuntu@$DRIVER_IP:~/.kube/config-loki-template"

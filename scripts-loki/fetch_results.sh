#!/usr/bin/env bash
# Pull results from bench-loki-driver to local results-loki/.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform-loki"
DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
[[ -n "$DRIVER_IP" && "$DRIVER_IP" != "null" ]] || { echo "ERROR: no driver IP" >&2; exit 1; }

for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -n "$c" && -f "$c" ]]; then SSH_KEY="$c"; break; fi
done

mkdir -p "$ROOT/results-loki"
echo "==> fetching ubuntu@$DRIVER_IP:hot-logs-bench/results/ -> $ROOT/results-loki/"
rsync -azP \
    -e "ssh -i $SSH_KEY -o StrictHostKeyChecking=accept-new" \
    "ubuntu@$DRIVER_IP:/home/ubuntu/hot-logs-bench/results/" \
    "$ROOT/results-loki/"
echo "==> done. files:"
ls -la "$ROOT/results-loki/" | tail -20

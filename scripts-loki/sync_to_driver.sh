#!/usr/bin/env bash
# rsync the project (loki-specific bits + Go sources) to bench-loki-driver.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform-loki"
DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
SSH_USER="${SSH_USER:-ubuntu}"
for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -n "$c" && -f "$c" ]]; then SSH_KEY="$c"; break; fi
done
[[ -n "${SSH_KEY:-}" && -f "$SSH_KEY" ]] || { echo "ERROR: no SSH key" >&2; exit 1; }
[[ -n "$DRIVER_IP" && "$DRIVER_IP" != "null" ]] || { echo "ERROR: no driver IP" >&2; exit 1; }
[[ -f "$ROOT/.env.loki" ]] || { echo "ERROR: run scripts-loki/dump_env.sh first" >&2; exit 1; }

REMOTE_DIR="/home/ubuntu/hot-logs-bench"
echo "==> syncing project to $SSH_USER@$DRIVER_IP:$REMOTE_DIR"
rsync -azP --delete \
    -e "ssh -i $SSH_KEY -o StrictHostKeyChecking=accept-new" \
    --exclude='.git/' \
    --exclude='.terraform/' \
    --exclude='.terraform.lock.hcl' \
    --exclude='datasets/' \
    --exclude='results/' \
    --exclude='bin/' \
    --exclude='*.tfstate*' \
    "$ROOT/" "$SSH_USER@$DRIVER_IP:$REMOTE_DIR/"
echo "==> done"

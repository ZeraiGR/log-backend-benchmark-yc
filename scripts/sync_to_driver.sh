#!/usr/bin/env bash
# Sync the local project tree to bench-driver via SSH. Run on Mac.
# Uses rsync over SSH with the laptop's private key; reads the driver's
# external IP from `terraform output`. Excludes heavy/transient dirs.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform"

if ! command -v rsync >/dev/null; then
    echo "ERROR: rsync not found. Install with 'brew install rsync'." >&2
    exit 1
fi

DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
if [[ -z "$DRIVER_IP" || "$DRIVER_IP" == "null" ]]; then
    echo "ERROR: bench-driver has no public IP. Use scripts/serial_console_upload.sh instead." >&2
    exit 1
fi
SSH_USER="${SSH_USER:-ubuntu}"
for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/diploma-project" \
         "$HOME/.ssh/bench" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -n "$c" && -f "$c" ]]; then SSH_KEY="$c"; break; fi
done
[[ -n "${SSH_KEY:-}" && -f "$SSH_KEY" ]] || {
    echo "ERROR: no SSH key found. Set SSH_KEY=~/.ssh/your-key." >&2
    exit 1
}
REMOTE_DIR="${REMOTE_DIR:-/home/ubuntu/hot-logs-bench}"

if [[ ! -f "$ROOT/.env.bench" ]]; then
    echo "ERROR: .env.bench missing. Run scripts/dump_env.sh first." >&2
    exit 1
fi

echo "==> syncing $ROOT -> $SSH_USER@$DRIVER_IP:$REMOTE_DIR"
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

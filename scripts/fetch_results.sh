#!/usr/bin/env bash
# Pull experiment results from bench-driver back to the laptop. Run on Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform"

DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
if [[ -z "$DRIVER_IP" || "$DRIVER_IP" == "null" ]]; then
    echo "ERROR: bench-driver has no public IP. Use scripts/fetch_results_via_s3.sh instead." >&2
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

mkdir -p "$ROOT/results"
echo "==> fetching $SSH_USER@$DRIVER_IP:$REMOTE_DIR/results/ -> $ROOT/results/"
rsync -azP \
    -e "ssh -i $SSH_KEY -o StrictHostKeyChecking=accept-new" \
    "$SSH_USER@$DRIVER_IP:$REMOTE_DIR/results/" \
    "$ROOT/results/"
echo "==> done. files:"
ls -la "$ROOT/results/" | tail -20

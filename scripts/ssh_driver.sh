#!/usr/bin/env bash
# Convenience wrapper: ssh into bench-driver using the public IP from
# terraform outputs. Pass any extra args to the underlying ssh.
#
# Examples:
#   ./scripts/ssh_driver.sh                          # interactive shell
#   ./scripts/ssh_driver.sh "cd hot-logs-bench && ls"   # run a command
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform"

DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
SSH_USER="${SSH_USER:-ubuntu}"

# SSH key fallback chain — matches provision.sh.
for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/diploma-project" \
         "$HOME/.ssh/bench" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -n "$c" && -f "$c" ]]; then SSH_KEY="$c"; break; fi
done
[[ -n "${SSH_KEY:-}" && -f "$SSH_KEY" ]] || {
    echo "ERROR: no SSH key found. Set SSH_KEY=~/.ssh/your-key." >&2
    exit 1
}

if [[ -z "$DRIVER_IP" || "$DRIVER_IP" == "null" ]]; then
    cat >&2 <<EOF
ERROR: bench-driver has no public IP (driver_public_ip = false).

This is the canonical "zero rate-quota" mode. Operator access goes via
YC serial console; file staging goes via scripts/serial_console_upload.sh.

To switch back to SSH-based access, set driver_public_ip = true in
terraform.tfvars and re-apply.
EOF
    exit 1
fi

exec ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new \
    "${SSH_USER}@${DRIVER_IP}" "$@"

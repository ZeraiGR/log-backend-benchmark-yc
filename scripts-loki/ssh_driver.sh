#!/usr/bin/env bash
# Convenience: ssh into bench-loki-driver via the public IP from
# terraform-loki output.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform-loki"
DRIVER_IP="${DRIVER_IP:-$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)}"
SSH_USER="${SSH_USER:-ubuntu}"
for c in "${SSH_KEY:-}" "$HOME/.ssh/diploma-project-key" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -n "$c" && -f "$c" ]]; then SSH_KEY="$c"; break; fi
done
[[ -n "${SSH_KEY:-}" && -f "$SSH_KEY" ]] || { echo "ERROR: no SSH key found" >&2; exit 1; }
[[ -n "$DRIVER_IP" && "$DRIVER_IP" != "null" ]] || { echo "ERROR: driver_external_ip empty — terraform applied?" >&2; exit 1; }

exec ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new "${SSH_USER}@${DRIVER_IP}" "$@"

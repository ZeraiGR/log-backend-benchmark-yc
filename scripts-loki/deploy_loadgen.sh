#!/usr/bin/env bash
# Run on bench-loki-driver. Builds the generator binary, installs it
# on bench-loki-loadgen along with otelcol-contrib, and starts a
# systemd otelcol service that pushes to the Loki gateway.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$PATH:/usr/local/go/bin:$HOME/go/bin"

set -a
# shellcheck disable=SC1090
source "$ROOT/.env.loki"
set +a

: "${LOADGEN_INTERNAL_IP:?}"
: "${LOKI_GATEWAY:?LOKI_GATEWAY not set — run scripts-loki/deploy_loki.sh first}"

SSH_KEY="$HOME/.ssh/bench"
if [[ ! -f "$SSH_KEY" ]]; then
    ssh-keygen -t ed25519 -f "$SSH_KEY" -N '' -C "ubuntu@bench-loki-driver" >/dev/null
    cat <<EOF >&2

==================================================================
A new SSH keypair was generated at $SSH_KEY for inside-VPC operations.

Add the public key below to terraform-loki/environments/bench/terraform.tfvars
(append to ssh_pubkey as a multi-line value), then on your Mac run:

  cd terraform-loki
  terraform apply -var-file=environments/bench/terraform.tfvars \\
      -replace=module.vms.yandex_compute_instance.loadgen

Public key:
$(cat "$SSH_KEY.pub")
==================================================================
EOF
    exit 1
fi

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY")

# ---- 1. build generator ------------------------------------------
echo "==> building generator"
cd "$ROOT"
go build -trimpath -o bin/generator ./generator/cmd/generator
ls -la bin/generator

# ---- 2. ship binary + config -------------------------------------
LG="ubuntu@$LOADGEN_INTERNAL_IP"
echo "==> ssh probe to $LG"
ssh "${SSH_OPTS[@]}" "$LG" "echo ok" || { echo "ERROR: ssh to loadgen failed" >&2; exit 1; }

ssh "${SSH_OPTS[@]}" "$LG" "sudo mkdir -p /opt/bench /etc/otelcol && sudo chown ubuntu:ubuntu /opt/bench"

# Kill any old generator so scp can overwrite (avoids 'Text file busy').
ssh "${SSH_OPTS[@]}" "$LG" "sudo systemctl stop otelcol 2>/dev/null; pkill -x generator 2>/dev/null; sleep 1; true"

scp "${SSH_OPTS[@]}" "$ROOT/bin/generator" "$LG:/opt/bench/generator"
ssh "${SSH_OPTS[@]}" "$LG" "chmod +x /opt/bench/generator"

scp "${SSH_OPTS[@]}" -r "$ROOT/profiles" "$LG:/opt/bench/"

# otelcol-contrib binary
ssh "${SSH_OPTS[@]}" "$LG" '
    if ! command -v otelcol-contrib >/dev/null; then
        cd /tmp
        curl -fsSL "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v0.151.0/otelcol-contrib_0.151.0_linux_amd64.tar.gz" -o otel.tgz
        tar -xzf otel.tgz
        sudo install -m 0755 otelcol-contrib /usr/local/bin/
        rm -f otel.tgz
    fi
    if [[ ! -s /etc/ssl/yandex/CA.pem ]]; then
        sudo mkdir -p /etc/ssl/yandex
        sudo curl -fsSL https://storage.yandexcloud.net/cloud-certs/CA.pem -o /etc/ssl/yandex/CA.pem
        sudo cp /etc/ssl/yandex/CA.pem /usr/local/share/ca-certificates/yandex-cloud.crt
        sudo update-ca-certificates >/dev/null
    fi
'

# config + env
scp "${SSH_OPTS[@]}" "$ROOT/scripts-loki/otelcol-loki.yaml" "$LG:/tmp/otelcol-config.yaml"
cat <<EOF | ssh "${SSH_OPTS[@]}" "$LG" "sudo tee /etc/otelcol/env >/dev/null"
LOKI_GATEWAY=${LOKI_GATEWAY}
LOKI_TENANT=${LOKI_TENANT:-bench}
EOF
ssh "${SSH_OPTS[@]}" "$LG" "sudo mv /tmp/otelcol-config.yaml /etc/otelcol/config.yaml"

# systemd unit
cat <<'EOF' | ssh "${SSH_OPTS[@]}" "$LG" "sudo tee /etc/systemd/system/otelcol.service >/dev/null"
[Unit]
Description=OpenTelemetry Collector (Loki experiment)
After=network.target

[Service]
EnvironmentFile=/etc/otelcol/env
ExecStart=/usr/local/bin/otelcol-contrib --config /etc/otelcol/config.yaml
Restart=on-failure
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

ssh "${SSH_OPTS[@]}" "$LG" "sudo systemctl daemon-reload && sudo systemctl enable --now otelcol"
sleep 3
state=$(ssh "${SSH_OPTS[@]}" "$LG" "systemctl is-active otelcol" 2>/dev/null || true)
if [[ "$state" == "active" ]]; then
    echo "==> otelcol active on $LOADGEN_INTERNAL_IP:4317"
else
    echo "ERROR: otelcol state=$state" >&2
    ssh "${SSH_OPTS[@]}" "$LG" "sudo journalctl -u otelcol -n 40 --no-pager" >&2 || true
    exit 1
fi

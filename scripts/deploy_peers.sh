#!/usr/bin/env bash
# Run on bench-driver. Distributes binaries and configs to the three
# peer VMs (load-gen, otelcol, ydb-adapter) and installs each as a
# systemd service. Idempotent.
#
# Prerequisites:
#   - bin/{generator,ydb-adapter} built locally (scripts/build_binaries.sh)
#   - ~/.ssh/bench keypair present (scripts/setup_internal_ssh.sh)
#   - Peer VMs already provisioned with bench-driver's pubkey in
#     authorized_keys (terraform apply -replace=...)
#   - .env.bench in repo root (scripts/dump_env.sh from local Mac
#     + serial-console heredoc)
#
# Usage:
#   ./scripts/deploy_peers.sh                # deploy all three peers
#   ./scripts/deploy_peers.sh otelcol        # deploy only otelcol
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSH_KEY="$HOME/.ssh/bench"

# Sanity-check that the SSH key actually exists before we try to use it.
if [[ ! -f "$SSH_KEY" ]]; then
    echo "ERROR: SSH private key not found at $SSH_KEY" >&2
    echo "       Run scripts/setup_internal_ssh.sh on this VM first." >&2
    exit 1
fi
if [[ ! -f "$SSH_KEY.pub" ]]; then
    echo "ERROR: SSH public key not found at $SSH_KEY.pub" >&2
    exit 1
fi

# Per-deploy ControlMaster socket dir. Multiplexing all ssh_to/scp_to
# calls through one TCP connection eliminates per-command auth, dodges
# sshd MaxStartups limits, and removes the "Permanently added" noise
# repeated for every command. ControlPersist auto-closes after 60s
# idle so we don't leave stale sockets around.
SSH_CTL_DIR=$(mktemp -d -t bench-ssh.XXXXXX)
# Cleanup at exit: kill any ssh master processes whose ControlPath
# lives under this dir, then nuke the dir. ControlPersist=60 means
# they'd self-expire anyway, but tidying is cheap.
cleanup_ssh_masters() {
    if [[ -d "$SSH_CTL_DIR" ]]; then
        for sock in "$SSH_CTL_DIR"/*; do
            [[ -S "$sock" ]] || continue
            # Find any ssh process using this socket and send SIGTERM.
            pkill -f "ControlPath=$sock" 2>/dev/null || true
        done
        rm -rf "$SSH_CTL_DIR"
    fi
}
trap cleanup_ssh_masters EXIT

SSH_OPTS=(
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o BatchMode=yes
    -o ConnectTimeout=10
    -o ControlMaster=auto
    -o ControlPath="$SSH_CTL_DIR/%h-%p-%r"
    -o ControlPersist=60
    -i "$SSH_KEY"
)

if [[ ! -f "$SSH_KEY" ]]; then
    echo "ERROR: $SSH_KEY missing. Run scripts/setup_internal_ssh.sh first." >&2
    exit 1
fi
if [[ ! -f "$ROOT/.env.bench" ]]; then
    echo "ERROR: .env.bench missing. Stage it via the serial-console heredoc." >&2
    exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ROOT/.env.bench"
set +a

# Peer addresses. Prefer env-injected internal IPs (provision.sh fills
# them from `terraform output`) so we don't depend on Yandex Cloud's
# automatic DNS, which publishes the Linux hostname (`load-gen`) rather
# than the resource name (`bench-load-gen`). Fall back to the Linux
# hostnames if the env is unset.
LOAD_GEN_HOST="${LOAD_GEN_HOST:-load-gen}"
OTELCOL_HOST="${OTELCOL_HOST:-otelcol}"
YDB_ADAPTER_HOST="${YDB_ADAPTER_HOST:-ydb-adapter}"

# resolve_host returns the address actually used for ssh: the short
# label maps to the corresponding *_HOST variable. Lets us write
# ssh_to bench-load-gen … in callers but actually connect to the IP.
resolve_host() {
    case "$1" in
        bench-load-gen)    echo "$LOAD_GEN_HOST" ;;
        bench-otelcol)     echo "$OTELCOL_HOST" ;;
        bench-ydb-adapter) echo "$YDB_ADAPTER_HOST" ;;
        *)                 echo "$1" ;;
    esac
}

ssh_to() {
    local short="$1"; shift
    local target rc=0
    target=$(resolve_host "$short")
    # `|| rc=$?` keeps set -e from killing us before the diagnostic
    # has a chance to print.
    ssh "${SSH_OPTS[@]}" "ubuntu@$target" "$@" || rc=$?
    if (( rc != 0 )); then
        echo "" >&2
        echo "ERROR: ssh ubuntu@$target ($short) failed with exit $rc" >&2
        echo "  remote command: $*" >&2
        if (( rc == 255 )); then
            echo "  exit 255 = SSH-level failure. Probing with -v:" >&2
            ssh -v "${SSH_OPTS[@]}" "ubuntu@$target" "echo ok" 2>&1 \
                | tail -25 | sed 's/^/    /' >&2 || true
        fi
    fi
    return $rc
}

scp_to() {
    local short="$1"; shift
    local target_path="$1"; shift
    local host rc=0
    host=$(resolve_host "$short")
    scp "${SSH_OPTS[@]}" "$@" "ubuntu@${host}:${target_path}" || rc=$?
    if (( rc != 0 )); then
        echo "" >&2
        echo "ERROR: scp -> ubuntu@$host:$target_path ($short) failed with exit $rc" >&2
        echo "  source(s): $*" >&2
        if (( rc == 255 )); then
            echo "  exit 255 = SSH-level failure. Probing the channel with ssh -v:" >&2
            ssh -v "${SSH_OPTS[@]}" "ubuntu@$host" "echo ok" 2>&1 \
                | tail -25 | sed 's/^/    /' >&2 || true
        fi
    fi
    return $rc
}

deploy_load_gen() {
    echo "===== bench-load-gen ====="
    [[ -x "$ROOT/bin/generator" ]] || { echo "bin/generator missing" >&2; return 1; }

    ssh_to bench-load-gen "sudo mkdir -p /opt/bench && sudo chown ubuntu:ubuntu /opt/bench"

    # Kill any generator still running from a previous abandoned run,
    # otherwise scp fails with "Text file busy".
    # Use `pkill -x generator` (matches /proc/<pid>/comm, i.e. just the
    # executable basename), NOT `pkill -f /opt/bench/generator` — the
    # latter would self-match the running pkill's own command line and
    # kill the parent shell, manifesting as ssh exit 255.
    ssh_to bench-load-gen "pkill -x generator 2>/dev/null; sleep 1; true"

    scp_to bench-load-gen /opt/bench/generator "$ROOT/bin/generator"
    # -r must come BEFORE the source path so scp parses it as a flag.
    scp_to bench-load-gen /opt/bench/ -r "$ROOT/profiles"
    ssh_to bench-load-gen "chmod +x /opt/bench/generator"
    echo "    generator deployed to /opt/bench/generator"
    echo "    profiles in /opt/bench/profiles/"
}

deploy_otelcol() {
    echo "===== bench-otelcol ====="
    local OTELCOL_VERSION="0.151.0"
    local TGZ="otelcol-contrib_${OTELCOL_VERSION}_linux_amd64.tar.gz"
    local URL="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_VERSION}/${TGZ}"

    ssh_to bench-otelcol "sudo mkdir -p /etc/otelcol /opt/bench && sudo chown ubuntu:ubuntu /opt/bench"

    # Install the Yandex Cloud CA bundle so the opensearch & clickhouse
    # exporters can verify YC-issued certs. Without this the collector
    # fails to start with x509 unknown-authority / file-not-found errors.
    ssh_to bench-otelcol '
        if [[ ! -s /etc/ssl/yandex/CA.pem ]]; then
            sudo mkdir -p /etc/ssl/yandex
            sudo curl -fsSL https://storage.yandexcloud.net/cloud-certs/CA.pem -o /etc/ssl/yandex/CA.pem
            sudo chmod 0644 /etc/ssl/yandex/CA.pem
            sudo cp /etc/ssl/yandex/CA.pem /usr/local/share/ca-certificates/yandex-cloud.crt
            sudo update-ca-certificates >/dev/null
        fi
    '

    # Install otelcol-contrib if missing.
    ssh_to bench-otelcol "command -v otelcol-contrib >/dev/null || (cd /tmp && curl -fsSL '$URL' -o otel.tgz && tar -xzf otel.tgz && sudo install -m 0755 otelcol-contrib /usr/local/bin/)"

    # Stop a possibly-crash-looping service before pushing new config.
    ssh_to bench-otelcol "sudo systemctl stop otelcol 2>/dev/null; true"

    # Push config + systemd unit + env file.
    scp_to bench-otelcol /tmp/otelcol-config.yaml "$ROOT/otelcol/config.yaml"
    scp_to bench-otelcol /tmp/otelcol.service     "$ROOT/otelcol/otelcol.service"

    # Build the env file from .env.bench + the YDB-adapter address.
    cat <<EOF | ssh_to bench-otelcol "sudo tee /etc/otelcol/env >/dev/null"
OPENSEARCH_HOST=${OPENSEARCH_ADDR%:*}
OPENSEARCH_PASSWORD=${OPENSEARCH_PASSWORD}
LOKI_GATEWAY_HOST=${LOKI_URL:-loki-gateway.bench.svc}
CLICKHOUSE_HOST=${CLICKHOUSE_ADDR%:*}
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD}
YDB_ADAPTER_HOST=${YDB_ADAPTER_HOST}
EOF

    ssh_to bench-otelcol "sudo mv /tmp/otelcol-config.yaml /etc/otelcol/config.yaml && sudo mv /tmp/otelcol.service /etc/systemd/system/ && sudo useradd -r -s /usr/sbin/nologin otelcol 2>/dev/null || true && sudo systemctl daemon-reload && sudo systemctl enable --now otelcol"

    # Verify active. If not, dump the journal so the user can see why.
    sleep 3
    state=$(ssh_to bench-otelcol "systemctl is-active otelcol" 2>/dev/null || true)
    if [[ "$state" == "active" ]]; then
        echo "    otelcol active on bench-otelcol:4317"
    else
        echo "ERROR: otelcol state=$state. Last 40 lines of journal:" >&2
        ssh_to bench-otelcol "sudo journalctl -u otelcol -n 40 --no-pager" >&2 || true
        return 1
    fi
}

deploy_ydb_adapter() {
    echo "===== bench-ydb-adapter ====="
    [[ -x "$ROOT/bin/ydb-adapter" ]] || { echo "bin/ydb-adapter missing" >&2; return 1; }

    ssh_to bench-ydb-adapter "sudo mkdir -p /opt/bench && sudo chown ubuntu:ubuntu /opt/bench"

    # Same YC CA install as on bench-otelcol — the adapter dials YDB
    # over grpcs:// and needs the cert chain to verify.
    ssh_to bench-ydb-adapter '
        if [[ ! -s /etc/ssl/yandex/CA.pem ]]; then
            sudo mkdir -p /etc/ssl/yandex
            sudo curl -fsSL https://storage.yandexcloud.net/cloud-certs/CA.pem -o /etc/ssl/yandex/CA.pem
            sudo chmod 0644 /etc/ssl/yandex/CA.pem
            sudo cp /etc/ssl/yandex/CA.pem /usr/local/share/ca-certificates/yandex-cloud.crt
            sudo update-ca-certificates >/dev/null
        fi
    '

    # Stop the running ydb-adapter so scp can overwrite the binary.
    # The systemd unit is restarted at the end of this function.
    ssh_to bench-ydb-adapter "sudo systemctl stop ydb-adapter 2>/dev/null; true"

    scp_to bench-ydb-adapter /opt/bench/ydb-adapter "$ROOT/bin/ydb-adapter"
    ssh_to bench-ydb-adapter "chmod +x /opt/bench/ydb-adapter"

    # systemd unit. The IAM token is fetched from instance metadata at
    # adapter startup; bench-ydb-adapter would need a SA attached for
    # this to work. As a stop-gap, the operator can paste an IAM_TOKEN
    # into /etc/bench/env on the adapter VM.
    cat <<EOF | ssh_to bench-ydb-adapter "sudo tee /etc/systemd/system/ydb-adapter.service >/dev/null"
[Unit]
Description=hot-logs YDB adapter
After=network.target

[Service]
EnvironmentFile=/etc/bench/env
ExecStart=/opt/bench/ydb-adapter --listen :8080 --ydb \${YDB_ENDPOINT} --table hot_logs
Restart=on-failure
LimitNOFILE=65536
User=ubuntu

[Install]
WantedBy=multi-user.target
EOF

    cat <<EOF | ssh_to bench-ydb-adapter "sudo mkdir -p /etc/bench && sudo tee /etc/bench/env >/dev/null"
YDB_ENDPOINT=${YDB_ENDPOINT}
EOF

    ssh_to bench-ydb-adapter "sudo systemctl daemon-reload && sudo systemctl enable --now ydb-adapter"
    sleep 3
    state=$(ssh_to bench-ydb-adapter "systemctl is-active ydb-adapter" 2>/dev/null || true)
    if [[ "$state" == "active" ]]; then
        echo "    ydb-adapter active on :8080"
    else
        echo "ERROR: ydb-adapter state=$state. Last 40 lines of journal:" >&2
        ssh_to bench-ydb-adapter "sudo journalctl -u ydb-adapter -n 40 --no-pager" >&2 || true
        return 1
    fi
}

case "${1:-all}" in
    all)
        deploy_load_gen
        deploy_otelcol
        deploy_ydb_adapter
        ;;
    load-gen|load_gen|loadgen)
        deploy_load_gen
        ;;
    otelcol)
        deploy_otelcol
        ;;
    ydb-adapter|ydb_adapter|adapter)
        deploy_ydb_adapter
        ;;
    *)
        echo "usage: $0 [all|load-gen|otelcol|ydb-adapter]" >&2
        exit 1
        ;;
esac

echo "deploy complete"

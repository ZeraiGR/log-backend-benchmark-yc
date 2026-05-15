#!/usr/bin/env bash
# Run on bench-driver. Installs the Linux prerequisites needed to
# build the Go binaries and apply schemas. Idempotent.
set -euo pipefail

GO_VERSION="${GO_VERSION:-1.25.3}"

echo "==> apt packages"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
    curl jq ca-certificates gnupg lsb-release tar git rsync

echo "==> Go ${GO_VERSION}"
if ! /usr/local/go/bin/go version 2>/dev/null | grep -q "go${GO_VERSION}"; then
    cd /tmp
    curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o go.tgz
    sudo rm -rf /usr/local/go
    sudo tar -C /usr/local -xzf go.tgz
    rm -f go.tgz
fi
sudo tee /etc/profile.d/bench.sh >/dev/null <<'EOF'
export PATH=$PATH:/usr/local/go/bin:$HOME/go/bin:$HOME/ydb/bin
EOF
sudo chmod 0644 /etc/profile.d/bench.sh

echo "==> ydb CLI"
if [[ ! -x "$HOME/ydb/bin/ydb" ]]; then
    curl -sSL https://storage.yandexcloud.net/yandexcloud-ydb/install.sh | bash
fi

echo "==> Yandex Cloud CA bundle"
sudo mkdir -p /etc/ssl/yandex
sudo curl -fsSL "https://storage.yandexcloud.net/cloud-certs/CA.pem" -o /etc/ssl/yandex/CA.pem
sudo chmod 0644 /etc/ssl/yandex/CA.pem
echo "    CA available at /etc/ssl/yandex/CA.pem"

# Install into the system trust store so gRPC clients (ydb CLI, Go SDKs)
# trust YC-issued certs without needing an explicit --ca-file flag. The
# .crt extension and update-ca-certificates run are mandatory.
sudo cp /etc/ssl/yandex/CA.pem /usr/local/share/ca-certificates/yandex-cloud.crt
sudo update-ca-certificates >/dev/null
echo "    CA added to system trust store"

# Re-export PATH so the rest of the session sees the new tools.
export PATH=$PATH:/usr/local/go/bin:$HOME/ydb/bin
echo "OK: $(go version 2>/dev/null); $(jq --version); ydb=$(test -x $HOME/ydb/bin/ydb && echo present)"

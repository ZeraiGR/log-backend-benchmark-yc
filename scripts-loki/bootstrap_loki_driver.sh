#!/usr/bin/env bash
# Run on bench-loki-driver. Installs everything needed for the Loki
# experiment: Go (for building the driver), kubectl, helm, jq,
# otelcol-contrib (so we can also generate from this VM if needed),
# Yandex Cloud CA bundle, awscli (for results upload).
set -euo pipefail

GO_VERSION="${GO_VERSION:-1.25.3}"
KUBECTL_VERSION="${KUBECTL_VERSION:-1.33.0}"
HELM_VERSION="${HELM_VERSION:-3.16.0}"
OTELCOL_VERSION="${OTELCOL_VERSION:-0.151.0}"

echo "==> apt packages"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
    curl jq ca-certificates gnupg lsb-release tar git rsync awscli

echo "==> Go ${GO_VERSION}"
if ! /usr/local/go/bin/go version 2>/dev/null | grep -q "go${GO_VERSION}"; then
    cd /tmp
    curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o go.tgz
    sudo rm -rf /usr/local/go
    sudo tar -C /usr/local -xzf go.tgz
    rm -f go.tgz
fi

echo "==> kubectl ${KUBECTL_VERSION}"
if ! kubectl version --client=true 2>/dev/null | grep -q "${KUBECTL_VERSION}"; then
    curl -fsSL "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" -o /tmp/kubectl
    sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
    rm -f /tmp/kubectl
fi

echo "==> helm ${HELM_VERSION}"
if ! helm version --short 2>/dev/null | grep -q "v${HELM_VERSION}"; then
    curl -fsSL "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" -o /tmp/helm.tgz
    tar -xzf /tmp/helm.tgz -C /tmp
    sudo install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm
    rm -rf /tmp/helm.tgz /tmp/linux-amd64
fi

echo "==> otelcol-contrib ${OTELCOL_VERSION}"
if ! /usr/local/bin/otelcol-contrib --version 2>/dev/null | grep -q "${OTELCOL_VERSION}"; then
    cd /tmp
    curl -fsSL "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_VERSION}/otelcol-contrib_${OTELCOL_VERSION}_linux_amd64.tar.gz" -o otel.tgz
    tar -xzf otel.tgz
    sudo install -m 0755 otelcol-contrib /usr/local/bin/
    rm -f otel.tgz
fi

echo "==> Yandex Cloud CA bundle"
sudo mkdir -p /etc/ssl/yandex
sudo curl -fsSL "https://storage.yandexcloud.net/cloud-certs/CA.pem" -o /etc/ssl/yandex/CA.pem
sudo chmod 0644 /etc/ssl/yandex/CA.pem
sudo cp /etc/ssl/yandex/CA.pem /usr/local/share/ca-certificates/yandex-cloud.crt
sudo update-ca-certificates >/dev/null

echo 'export PATH=$PATH:/usr/local/go/bin:$HOME/go/bin' \
    | sudo tee /etc/profile.d/bench.sh >/dev/null
sudo chmod 0644 /etc/profile.d/bench.sh

export PATH="$PATH:/usr/local/go/bin:$HOME/go/bin"
echo "OK: $(go version 2>/dev/null); kubectl=$(kubectl version --client=true -o yaml | grep gitVersion | head -1); helm=$(helm version --short 2>/dev/null); otelcol=$(otelcol-contrib --version 2>/dev/null | head -1)"

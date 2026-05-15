#!/usr/bin/env bash
# Run on bench-loki-driver. Builds the Go driver binary used to issue
# Q1-Q4 against Loki. Generator binary is built+shipped by
# deploy_loadgen.sh; this script just produces ./bin/driver locally.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p bin
if [[ -x /usr/local/go/bin/go ]]; then
    export PATH="/usr/local/go/bin:$PATH"
fi
echo "go: $(go version)"
echo "==> generator"
go build -trimpath -o bin/generator ./generator/cmd/generator
echo "==> driver"
go build -trimpath -o bin/driver ./driver/cmd/driver
ls -la bin/

#!/usr/bin/env bash
# Run on bench-driver after Go is installed. Builds the three Go
# binaries used in a distributed run:
#   bin/generator    -> shipped to bench-load-gen
#   bin/ydb-adapter  -> shipped to bench-ydb-adapter
#   bin/driver       -> stays on bench-driver
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

mkdir -p bin

# Prefer the locally-installed Go (1.25.x); fall back to whatever's on PATH.
if [[ -x /usr/local/go/bin/go ]]; then
    export PATH="/usr/local/go/bin:$PATH"
fi
echo "go: $(go version)"

echo "==> generator"
go build -trimpath -o bin/generator ./generator/cmd/generator
echo "==> ydb-adapter"
go build -trimpath -o bin/ydb-adapter ./ydb-adapter/cmd/ydb-adapter
echo "==> driver"
go build -trimpath -o bin/driver ./driver/cmd/driver

ls -la bin/

#!/usr/bin/env bash
# Pull experiment results from bench-driver back to the laptop when
# bench-driver has no public IP. The driver-side step (run on the VM)
# uploads results to s3://bench-datasets/results-*.tgz using static
# keys from /etc/bench/s3-creds; this script downloads on the Mac.
#
# Run on bench-driver first (via serial console):
#   tar czf /tmp/results.tgz results/
#   yc storage s3api put-object  # or aws --endpoint=storage.yandexcloud.net cp
#
# Then on Mac:
#   ./scripts/fetch_results_via_s3.sh                  # downloads latest
#   ./scripts/fetch_results_via_s3.sh results-202605...tgz   # specific
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUCKET="${BUCKET:-bench-datasets}"
PREFIX="${PREFIX:-results-}"
KEY="${1:-}"

mkdir -p "$ROOT/results"

if [[ -z "$KEY" ]]; then
    echo "==> looking for the latest $PREFIX* in s3://$BUCKET/"
    KEY=$(yc storage s3 ls "s3://$BUCKET/" 2>/dev/null \
          | awk -v p="$PREFIX" '$NF ~ p {print $NF}' \
          | sort | tail -1)
    [[ -n "$KEY" ]] || { echo "ERROR: no $PREFIX* objects found in $BUCKET" >&2; exit 1; }
    echo "    latest: $KEY"
fi

LOCAL="$ROOT/results/$KEY"
echo "==> downloading s3://$BUCKET/$KEY -> $LOCAL"
yc storage s3 cp "s3://$BUCKET/$KEY" "$LOCAL"

case "$KEY" in
    *.tgz|*.tar.gz)
        echo "==> extracting"
        tar -xzf "$LOCAL" -C "$ROOT"
        ls -la "$ROOT/results/"
        ;;
esac

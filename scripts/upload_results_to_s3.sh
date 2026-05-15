#!/usr/bin/env bash
# Run on bench-driver. Packs results/ into a tarball and uploads it to
# s3://bench-datasets so the Mac can pull it down without SSH. Used in
# the no-public-IP workflow.
#
# Requires AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY in the environment
# (paste them from `terraform output -raw loki_access_key/loki_secret_key`
# on the Mac). The IAM service account on bench-driver has only
# ydb.editor + storage.viewer — not enough to write Object Storage.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUCKET="${BUCKET:-bench-datasets}"
KEY="${KEY:-results-$(date -u +%Y%m%dT%H%M%SZ).tgz}"

[[ -d "$ROOT/results" ]] || { echo "no results/ dir under $ROOT" >&2; exit 1; }
[[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] || {
    cat >&2 <<EOF
ERROR: AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY not set.

On Mac, grab the static keys produced by Terraform:
  yc storage bucket get bench-datasets  # confirm it exists
  cd terraform
  terraform output -raw loki_access_key
  terraform output -raw loki_secret_key

Then on bench-driver:
  export AWS_ACCESS_KEY_ID='<key>'
  export AWS_SECRET_ACCESS_KEY='<secret>'
  bash scripts/upload_results_to_s3.sh
EOF
    exit 1
}

if ! command -v aws >/dev/null; then
    sudo apt-get update -qq
    sudo apt-get install -y --no-install-recommends awscli
fi

PKG=$(mktemp -t bench-results.XXXXXX.tgz)
trap 'rm -f "$PKG"' EXIT
tar -C "$ROOT" -czf "$PKG" results/
SIZE=$(du -h "$PKG" | awk '{print $1}')

echo "==> uploading $SIZE -> s3://$BUCKET/$KEY"
aws --endpoint-url=https://storage.yandexcloud.net \
    s3 cp "$PKG" "s3://$BUCKET/$KEY"

echo
echo "On Mac, fetch with:"
echo "  ./scripts/fetch_results_via_s3.sh '$KEY'"

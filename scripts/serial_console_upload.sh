#!/usr/bin/env bash
# Stage the project for pickup over the YC serial console.
#
# Used when bench-driver has no public IP (driver_public_ip = false in
# Terraform) — the canonical "zero rate-quota" setup. Splits the
# artefact into two halves:
#
#   1. Public tarball (schemas, scripts, profiles, otelcol) — no
#      secrets; uploaded to bench-datasets with public-read ACL so a
#      bare `curl` from inside the VM works without any auth.
#   2. Inline .env.bench heredoc — printed to stdout, you paste it
#      inside the serial console. Passwords never leave your machine
#      through Object Storage.
#
# Run on Mac:
#   ./scripts/dump_env.sh                # generate .env.bench locally
#   ./scripts/serial_console_upload.sh   # publish artefacts + print paste block
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUCKET="${BUCKET:-bench-datasets}"
KEY="${KEY:-bootstrap-$(date -u +%Y%m%dT%H%M%SZ).tgz}"

if [[ ! -f "$ROOT/.env.bench" ]]; then
    echo "ERROR: .env.bench missing. Run scripts/dump_env.sh first." >&2
    exit 1
fi

PKG="$(mktemp -t bench-serial.XXXXXX.tgz)"
trap 'rm -f "$PKG"' EXIT

echo "==> tarballing project (no secrets)"
# COPYFILE_DISABLE=1 + --no-mac-metadata strip macOS xattrs that GNU tar
# warns about on extraction.
COPYFILE_DISABLE=1 tar -C "$ROOT" \
    --exclude='.git' --exclude='datasets' --exclude='results' \
    --exclude='.terraform*' --exclude='.env.bench' --exclude='bin' \
    --no-mac-metadata --no-xattrs \
    -czf "$PKG" \
    schemas scripts profiles otelcol generator driver ydb-adapter \
    loki go.work README.md 2>/dev/null || \
COPYFILE_DISABLE=1 tar -C "$ROOT" \
    --exclude='.git' --exclude='datasets' --exclude='results' \
    --exclude='.terraform*' --exclude='.env.bench' --exclude='bin' \
    -czf "$PKG" \
    schemas scripts profiles otelcol generator driver ydb-adapter \
    loki go.work README.md

SIZE=$(du -h "$PKG" | awk '{print $1}')
echo "==> uploading $SIZE to s3://$BUCKET/$KEY (public-read)"
yc storage s3api put-object \
    --bucket "$BUCKET" \
    --key "$KEY" \
    --body "$PKG" \
    --acl public-read >/dev/null

URL="https://storage.yandexcloud.net/$BUCKET/$KEY"

cat <<BANNER

===================================================================
Open the YC web console -> Compute -> bench-driver -> Serial console.
Log in as 'ubuntu' with the password you set in driver_console_password.
Then paste the block below in one go:
===================================================================

# 1. Pull the public tarball (no secrets):
curl -fsSL '$URL' -o /tmp/bench.tgz
mkdir -p ~/hot-logs-bench && tar -xzf /tmp/bench.tgz -C ~/hot-logs-bench
cd ~/hot-logs-bench

# 2. Reconstruct .env.bench (passwords kept off the public bucket):
cat >.env.bench <<'ENV_EOF'
$(cat "$ROOT/.env.bench")
ENV_EOF
chmod 0600 .env.bench

# 3. Install prerequisites and apply schemas:
bash scripts/bootstrap_driver.sh
BENCH_ENV=./.env.bench bash scripts/apply_schemas.sh

===================================================================

After schemas apply, delete the public tarball on your Mac with:
    yc storage s3api delete-object --bucket $BUCKET --key '$KEY'
BANNER

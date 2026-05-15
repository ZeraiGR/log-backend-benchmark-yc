#!/usr/bin/env bash
# Apply DDL to every backend after Terraform finishes provisioning.
# Loads endpoints/credentials from $BENCH_ENV; defaults to .env.bench
# at the repo root (produced by scripts/dump_env.sh) when running
# locally, or /etc/bench/env when running on the bench-driver VM.
set -euo pipefail

# Non-interactive ssh sessions don't source /etc/profile.d/*, so the
# tools bootstrap_driver.sh installs aren't on PATH by default. Add
# them explicitly here so `ydb`, `go`, etc. are found.
export PATH="$PATH:/usr/local/go/bin:$HOME/ydb/bin:$HOME/go/bin"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -n "${BENCH_ENV:-}" ]]; then
    ENV_FILE="$BENCH_ENV"
elif [[ -f "$ROOT/.env.bench" ]]; then
    ENV_FILE="$ROOT/.env.bench"
elif [[ -f "/etc/bench/env" ]]; then
    ENV_FILE="/etc/bench/env"
else
    echo "ERROR: no env file found." >&2
    echo "Run 'scripts/dump_env.sh' to generate .env.bench, or set BENCH_ENV." >&2
    exit 1
fi

echo "loading env from $ENV_FILE"
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

: "${CLICKHOUSE_ADDR:?CLICKHOUSE_ADDR not set in $ENV_FILE}"
: "${CLICKHOUSE_PASSWORD:?CLICKHOUSE_PASSWORD not set in $ENV_FILE}"
: "${OPENSEARCH_PASSWORD:?OPENSEARCH_PASSWORD not set in $ENV_FILE}"

# Yandex Cloud-issued certificates use a private CA chain that's not in
# Ubuntu's default trust store. Download it once and use it for every
# managed-service curl invocation.
# Yandex Cloud-issued certificates use a private CA chain that is not
# in Ubuntu's default trust store. bootstrap_driver.sh installs the
# bundle at /etc/ssl/yandex/CA.pem; fall back to /tmp on systems
# where bootstrap hasn't run.
YC_CA="${YC_CA:-/etc/ssl/yandex/CA.pem}"
if [[ ! -s "$YC_CA" ]]; then
    YC_CA="/tmp/yandex-cloud-ca.pem"
    [[ -s "$YC_CA" ]] || curl -fsSL --max-time 30 "https://storage.yandexcloud.net/cloud-certs/CA.pem" -o "$YC_CA"
fi
export YC_CA

echo "=== ClickHouse ==="
# Use the HTTPS interface (port 8443) so we don't depend on the
# clickhouse-client binary, which is not easily installable on macOS
# behind a Russian network filter (GitHub release downloads time out).
CH_HOST_ONLY="${CLICKHOUSE_ADDR%:*}"
CH_URL="https://${CH_HOST_ONLY}:8443/"
CH_USER="${CLICKHOUSE_USER:-bench}"

for SQL in "$ROOT"/schemas/clickhouse/*.sql; do
    echo "--> $SQL"
    # ClickHouse 26 removed the HTTP `multiquery` flag. Strip line
    # comments first (so any `;` inside `-- ...` doesn't fake a
    # statement boundary), then split at real `;` and POST each
    # statement separately.
    SQL_CLEAN=$(sed -E 's/--[^\n]*$//' "$SQL")
    while IFS= read -r -d ';' STMT; do
        STMT_FLAT=$(printf '%s' "$STMT" | tr '\n' ' ')
        [[ -z "${STMT_FLAT// /}" ]] && continue
        HTTP_CODE=$(curl -sS --max-time 30 -o /tmp/ch.out -w '%{http_code}' \
            --cacert "$YC_CA" \
            --user "${CH_USER}:${CLICKHOUSE_PASSWORD}" \
            --data-binary "$STMT_FLAT" \
            "${CH_URL}?database=bench") || true
        if [[ "$HTTP_CODE" != "200" ]]; then
            echo "ERROR: clickhouse returned HTTP $HTTP_CODE" >&2
            echo "STATEMENT: $STMT_FLAT" >&2
            cat /tmp/ch.out >&2
            exit 1
        fi
    done <<<"$SQL_CLEAN"
done

echo "=== OpenSearch ==="
OPENSEARCH_URL="${OPENSEARCH_URL:-https://${OPENSEARCH_ADDR%:*}:9200}" \
    bash "$ROOT/schemas/opensearch/apply.sh"

echo "=== YDB ==="
# YC's ydb_full_endpoint includes the ?database=... query string;
# the CLI wants just grpcs://host:port for -e and the path for -d.
YDB_HOST_ENDPOINT="${YDB_ENDPOINT%%/\?*}"

# Authenticate via IAM_TOKEN (preferred when running on a VM without a
# service account attached). Falls back to the VM's metadata service if
# IAM_TOKEN is unset (works when an SA with ydb.editor is attached).
YDB_AUTH=()
if [[ -n "${IAM_TOKEN:-}" ]]; then
    TOKEN_FILE=$(mktemp)
    chmod 0600 "$TOKEN_FILE"
    printf '%s' "$IAM_TOKEN" > "$TOKEN_FILE"
    YDB_AUTH=(--iam-token-file "$TOKEN_FILE")
    trap 'rm -f "$TOKEN_FILE"' EXIT
else
    YDB_AUTH=(--use-metadata-credentials)
fi

for YQL in "$ROOT"/schemas/ydb/*.yql; do
    echo "--> $YQL"
    # Hard 90-second cap so a stalled gRPC call can't hang the whole
    # provision flow. `timeout` returns 124 on expiry.
    # </dev/null prevents the CLI from waiting on stdin under ssh.
    # --ca-file: passed explicitly in case bootstrap's
    #   update-ca-certificates hasn't taken effect yet on this shell.
    rc=0
    out=$(timeout 90 ydb \
            --endpoint "$YDB_HOST_ENDPOINT" \
            --database "$YDB_DATABASE" \
            --ca-file /etc/ssl/yandex/CA.pem \
            "${YDB_AUTH[@]}" \
            yql -f "$YQL" </dev/null 2>&1) || rc=$?
    echo "$out"

    if [[ $rc -eq 0 ]]; then
        continue
    fi
    if [[ $rc -eq 124 ]]; then
        echo "ERROR: ydb timed out after 90s on $(basename "$YQL")." >&2
        exit $rc
    fi
    # Treat "already exists" responses as success (idempotent re-apply).
    # YDB returns these for ADD INDEX of an existing index and for
    # CREATE TABLE when CREATE TABLE IF NOT EXISTS isn't supported.
    if grep -qiE 'already exists|path exist|table name conflict' <<<"$out"; then
        echo "    (object already exists — treating as idempotent success)"
        continue
    fi
    echo "ERROR: ydb exited $rc on $(basename "$YQL")" >&2
    exit $rc
done

#!/usr/bin/env bash
# Run the full benchmark loop against locally-containerised backends.
# Produces a JSONL file in results/ with the same shape as the cloud
# run, so downstream analysis notebooks consume both identically.
#
# Backends covered: ClickHouse (base + bloom variants) + OpenSearch.
# YDB and Loki are not part of the local stack; the driver just skips
# any backend not in --systems.
#
# Configurable via env:
#   RECORDS=50000          # how many records to generate
#   PROFILE=base           # profile name under profiles/ (no .yaml)
#   WARMUP=3               # warmup runs per hot scenario
#   MEASURE=10             # measured runs per hot scenario
#   SYSTEMS=...            # override default 3-system list
#   SCENARIOS=Q1,Q2,Q3,Q4
#   KEEP_DOCKER=1          # don't tear down compose at the end
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$ROOT/local/docker-compose.yml"
RUN_ID="${RUN_ID:-local-$(date -u +%Y%m%dT%H%M%SZ)}"

PROFILE="${PROFILE:-cardinality-1k}"
RECORDS="${RECORDS:-50000}"
# ID-pool size the driver will use; must match the profile's
# *_id_cardinality. cardinality-1k.yaml sets both to 1000.
ID_POOL_SIZE="${ID_POOL_SIZE:-1000}"
WARMUP="${WARMUP:-3}"
MEASURE="${MEASURE:-10}"
SYSTEMS="${SYSTEMS:-clickhouse-base,clickhouse-bloom,opensearch}"
SCENARIOS="${SCENARIOS:-Q1,Q2,Q3,Q4}"

CH_HTTP="http://127.0.0.1:18123"
CH_USER="bench"
CH_PASS="bench"
CH_DB="bench"
OS_HTTP="http://127.0.0.1:19200"
DATASET="$ROOT/datasets/${RUN_ID}.jsonl"
RESULTS="$ROOT/results/${RUN_ID}.jsonl"
mkdir -p "$(dirname "$DATASET")" "$(dirname "$RESULTS")"

cleanup() {
    if [[ "${KEEP_DOCKER:-0}" != "1" ]]; then
        echo "==> tearing down compose stack (set KEEP_DOCKER=1 to keep it)"
        docker compose -f "$COMPOSE_FILE" down -v --remove-orphans >/dev/null 2>&1 || true
    else
        echo "==> KEEP_DOCKER=1, leaving stack running. Tear down with:"
        echo "    docker compose -f $COMPOSE_FILE down -v"
    fi
}
trap cleanup EXIT

# ---- 1. start backends ----
echo "==> starting docker compose"
docker compose -f "$COMPOSE_FILE" up -d --wait clickhouse opensearch
echo "==> backends healthy"

# ---- 2. apply schemas ----
echo "==> applying ClickHouse DDL"
ch_post() {
    local payload="$1"
    local code
    code=$(curl -sS -o /tmp/ch.local.out -w '%{http_code}' \
        --user "${CH_USER}:${CH_PASS}" \
        --data-binary "$payload" \
        "${CH_HTTP}/?database=${CH_DB}")
    if [[ "$code" != "200" ]]; then
        echo "ClickHouse error ($code): $(cat /tmp/ch.local.out)" >&2
        return 1
    fi
}

# Database first (bench user already has it but the local image creates
# it via env; CREATE IF NOT EXISTS is idempotent).
ch_post "CREATE DATABASE IF NOT EXISTS ${CH_DB}"

# Apply each .sql, splitting on `;` after stripping line comments.
for SQL in "$ROOT"/schemas/clickhouse/*.sql; do
    echo "    -> $(basename "$SQL")"
    # BSD sed (macOS) doesn't recognize \n inside character classes;
    # `--.*$` strips line comments correctly because sed processes the
    # input line-by-line anyway.
    SQL_CLEAN=$(sed -E 's/--.*$//' "$SQL")
    while IFS= read -r -d ';' STMT; do
        # Collapse whitespace + drop comments-only / blank chunks.
        STMT_FLAT=$(printf '%s' "$STMT" | tr '\n' ' ' | awk '{$1=$1; print}')
        # Skip if no letter chars remain (i.e. whitespace/punctuation only).
        [[ "$STMT_FLAT" =~ [A-Za-z] ]] || continue
        ch_post "$STMT_FLAT"
    done <<<"$SQL_CLEAN"
done

echo "==> applying OpenSearch index template + ISM policy"
curl -sS -X PUT "${OS_HTTP}/_index_template/hot-logs-template" \
    -H 'Content-Type: application/json' \
    --data-binary @"$ROOT/schemas/opensearch/index_template.json" >/dev/null
# OS distro 3.x without security plugin still has the ISM API.
curl -sS -X PUT "${OS_HTTP}/_plugins/_ism/policies/hot-logs-retention" \
    -H 'Content-Type: application/json' \
    --data-binary @"$ROOT/schemas/opensearch/ism_policy.json" >/dev/null || \
    echo "    (ISM policy step is optional locally; ignoring failure)"

# Pre-create the rollover-target index with the alias the template expects.
curl -sS -X PUT "${OS_HTTP}/hot-logs-000001" \
    -H 'Content-Type: application/json' \
    --data '{"aliases":{"hot-logs":{"is_write_index":true}}}' >/dev/null

# ---- 3. build Go binaries ----
echo "==> building Go binaries"
mkdir -p "$ROOT/bin"
( cd "$ROOT" && go build -trimpath -o bin/generator ./generator/cmd/generator )
( cd "$ROOT" && go build -trimpath -o bin/driver    ./driver/cmd/driver    )

# ---- 4. generate dataset ----
echo "==> generating $RECORDS records via profiles/${PROFILE}.yaml"
"$ROOT/bin/generator" \
    --profile "$ROOT/profiles/${PROFILE}.yaml" \
    --mode file \
    --output "$DATASET" \
    --records "$RECORDS" \
    --workers 1 \
    --stats-interval 0
# Workers=1 so the generator's CardinalityPool (seeded from cfg.Seed)
# matches the driver's IDPool (seeded from --seed). With workers > 1
# each worker XORs the seed and the pools diverge.
echo "    dataset: $DATASET ($(wc -l <"$DATASET") rows, $(du -h "$DATASET" | awk '{print $1}'))"

# ---- 5. bulk load ----
echo "==> bulk loading into ClickHouse (both variants)"
# date_time_input_format=best_effort lets ClickHouse parse the
# RFC3339Nano timestamps the generator emits (e.g. 2026-05-04T12:50Z).
CH_INSERT_QS="database=${CH_DB}&date_time_input_format=best_effort"
for TABLE in hot_logs_base hot_logs_bloom; do
    echo "    -> $TABLE"
    code=$(curl -sS -o /tmp/ch.local.out -w '%{http_code}' \
        --user "${CH_USER}:${CH_PASS}" \
        --data-binary @"$DATASET" \
        "${CH_HTTP}/?${CH_INSERT_QS}&query=INSERT+INTO+${TABLE}+FORMAT+JSONEachRow")
    [[ "$code" == "200" ]] || { echo "load failed ($code): $(cat /tmp/ch.local.out)" >&2; exit 1; }
done

echo "==> bulk loading into OpenSearch"
SPLIT_DIR=$(mktemp -d)
trap 'rm -rf "$SPLIT_DIR"; cleanup' EXIT
split -l 5000 "$DATASET" "$SPLIT_DIR/chunk-"
for CHUNK_FILE in "$SPLIT_DIR"/chunk-*; do
    awk '{ printf "{\"index\":{\"_index\":\"hot-logs-000001\"}}\n%s\n", $0 }' \
        "$CHUNK_FILE" > "$CHUNK_FILE.bulk"
    code=$(curl -sS -o /tmp/os.local.out -w '%{http_code}' \
        -H 'Content-Type: application/x-ndjson' \
        -X POST "${OS_HTTP}/_bulk" \
        --data-binary @"$CHUNK_FILE.bulk")
    [[ "$code" == "200" ]] || { echo "_bulk failed ($code)" >&2; head -c 800 /tmp/os.local.out >&2; exit 1; }
    if grep -q '"errors":true' /tmp/os.local.out; then
        echo "OpenSearch reported per-doc errors:" >&2
        head -c 800 /tmp/os.local.out >&2
        exit 1
    fi
done
curl -sS -X POST "${OS_HTTP}/hot-logs-000001/_refresh" >/dev/null
rm -rf "$SPLIT_DIR"

# Quick sanity probe — should be > 0 in both backends.
CH_ROWS=$(curl -sS --user "${CH_USER}:${CH_PASS}" \
    --data-binary "SELECT count() FROM ${CH_DB}.hot_logs_base FORMAT TabSeparated" \
    "${CH_HTTP}/")
OS_ROWS=$(curl -sS "${OS_HTTP}/hot-logs/_count" | sed -E 's/.*"count":([0-9]+).*/\1/')
echo "==> loaded: clickhouse=${CH_ROWS}, opensearch=${OS_ROWS}"

# ---- 6. run driver ----
echo "==> running driver (warmup=$WARMUP, measure=$MEASURE)"
"$ROOT/bin/driver" \
    --systems "$SYSTEMS" \
    --scenarios "$SCENARIOS" \
    --warmup "$WARMUP" \
    --measure "$MEASURE" \
    --run-id "$RUN_ID" \
    --factor "local-${PROFILE}" \
    --id-pool-size "$ID_POOL_SIZE" \
    --clickhouse-addr "127.0.0.1:19000" \
    --clickhouse-db   "${CH_DB}" \
    --clickhouse-user "${CH_USER}" \
    --clickhouse-password "${CH_PASS}" \
    --clickhouse-tls=false \
    --opensearch-addr "${OS_HTTP}" \
    --opensearch-user "admin" \
    --opensearch-password "" \
    --out "$RESULTS"

echo
echo "==> done"
echo "    results: $RESULTS"
echo "    rows   : $(wc -l <"$RESULTS")"
echo "    head   :"
head -3 "$RESULTS" | sed 's/^/      /'

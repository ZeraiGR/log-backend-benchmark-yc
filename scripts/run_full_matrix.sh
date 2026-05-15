#!/usr/bin/env bash
# Sweep every factor level via the distributed pipeline. Each profile
# is its own complete experimental run: ingest -> wait -> driver. Every
# run produces results/<run-id>.<factor>.jsonl on bench-driver.
#
# Run ON bench-driver after deploy_peers.sh has provisioned all peers.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

FACTORS=(
    "cardinality-1k"
    "cardinality-100k"
    "cardinality-1m"
    "volume-1gb"
    "volume-10gb"
    "burst"
)
# volume-100gb intentionally omitted — the trimmed disk preset (100 GB
# managed-service SSD) cannot hold it. Add it back once you raise the
# network-ssd quota and bump disk_size_gb in terraform/main.tf.

# Pass through LOAD_GEN_HOST / OTELCOL_HOST / YDB_ADAPTER_HOST if the
# caller (provision.sh) set them — keeps the distributed runner from
# depending on YC DNS.
EXPORT_VARS=(LOAD_GEN_HOST OTELCOL_HOST YDB_ADAPTER_HOST INGEST_DURATION
             SYSTEMS SCENARIOS WARMUP MEASURE)

FAILED=()
for NAME in "${FACTORS[@]}"; do
    echo
    echo "===== factor=$NAME ====="
    env_args=()
    for v in "${EXPORT_VARS[@]}"; do
        [[ -n "${!v:-}" ]] && env_args+=("$v=${!v}")
    done
    env "${env_args[@]}" \
        PROFILE="profiles/${NAME}.yaml" \
        FACTOR="$NAME" \
        RUN_ID="$(date -u +%Y%m%dT%H%M%SZ).${NAME}" \
        bash "$ROOT/scripts/run_distributed_experiment.sh" \
        || { echo "FACTOR=$NAME failed; continuing"; FAILED+=("$NAME"); }
done

echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
    echo "all factors completed successfully"
else
    echo "completed with ${#FAILED[@]} failure(s): ${FAILED[*]}"
    exit 1
fi

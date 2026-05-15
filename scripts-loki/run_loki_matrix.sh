#!/usr/bin/env bash
# Run on bench-loki-driver. Sweeps every factor profile against Loki.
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

EXPORT_VARS=(INGEST_DURATION SETTLE WARMUP MEASURE LOADGEN_INTERNAL_IP LOKI_GATEWAY LOKI_TENANT)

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
        bash "$ROOT/scripts-loki/run_loki_experiment.sh" \
        || { echo "FACTOR=$NAME failed; continuing"; FAILED+=("$NAME"); }
done

echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
    echo "all loki factors completed"
else
    echo "completed with ${#FAILED[@]} failure(s): ${FAILED[*]}"
    exit 1
fi

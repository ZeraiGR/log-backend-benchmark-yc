#!/usr/bin/env bash
# Materialise every benchmark dataset from a fixed seed and upload the
# gzipped JSONL artefacts to the bench-datasets S3 bucket.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/datasets"
mkdir -p "$OUT"

PROFILES=(
    "cardinality-1k"
    "cardinality-100k"
    "cardinality-1m"
    "volume-1gb"
    "volume-10gb"
    "volume-100gb"
    "burst"
    "base"
)

for NAME in "${PROFILES[@]}"; do
    PROFILE="$ROOT/profiles/${NAME}.yaml"
    if [[ ! -f "$PROFILE" ]]; then
        echo "skip: $PROFILE not found"
        continue
    fi
    echo "==> generating $NAME"
    (
        cd "$ROOT/generator"
        # --records=0 lets the profile's target_records (volume profiles)
        # control the count. cardinality / burst profiles default to a
        # capped run via the env override below.
        RECORDS="${OVERRIDE_RECORDS:-0}"
        go run ./cmd/generator \
            --profile "$PROFILE" \
            --mode file \
            --output "$OUT/${NAME}.jsonl.gz" \
            --records "$RECORDS" \
            --workers 4 \
            --stats-interval 0
    )
done

if command -v yc >/dev/null && [[ "${UPLOAD:-false}" == "true" ]]; then
    for NAME in "${PROFILES[@]}"; do
        FILE="$OUT/${NAME}.jsonl.gz"
        [[ -f "$FILE" ]] || continue
        echo "==> uploading $FILE"
        yc storage s3 cp "$FILE" "s3://bench-datasets/${NAME}.jsonl.gz"
    done
fi

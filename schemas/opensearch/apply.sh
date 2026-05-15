#!/usr/bin/env bash
# Apply OpenSearch index template + ISM policy. Requires curl + jq.
#
# Env:
#   OPENSEARCH_URL   e.g. https://rc1a-xxx.mdb.yandexcloud.net:9200
#   OPENSEARCH_USER  default: admin
#   OPENSEARCH_PASSWORD
set -euo pipefail

: "${OPENSEARCH_URL:?required}"
: "${OPENSEARCH_PASSWORD:?required}"
USER="${OPENSEARCH_USER:-admin}"
YC_CA="${YC_CA:-/tmp/yandex-cloud-ca.pem}"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Same Yandex Cloud CA is used for OpenSearch as for ClickHouse.
if [[ ! -s "$YC_CA" ]]; then
    curl -fsSL "https://storage.yandexcloud.net/cloud-certs/CA.pem" -o "$YC_CA"
fi

# Apply a JSON document at a URL; tolerate 409 (already-exists) so
# the script is idempotent across re-runs.
apply_json() {
    local file="$1" url="$2"
    local tmp_body code
    tmp_body=$(mktemp)
    code=$(curl -sS --max-time 30 --cacert "$YC_CA" \
        -u "$USER:$OPENSEARCH_PASSWORD" \
        -H "Content-Type: application/json" \
        -X PUT "$url" \
        --data-binary @"$file" \
        -o "$tmp_body" -w '%{http_code}')
    case "$code" in
        200|201)
            jq . "$tmp_body" 2>/dev/null || cat "$tmp_body"
            ;;
        409)
            echo "    (already exists — skipping, ok for re-runs)"
            ;;
        *)
            echo "ERROR: HTTP $code from $url" >&2
            jq . "$tmp_body" >&2 2>/dev/null || cat "$tmp_body" >&2
            rm -f "$tmp_body"
            exit 1
            ;;
    esac
    rm -f "$tmp_body"
}

apply_json "$DIR/index_template.json" "$OPENSEARCH_URL/_index_template/hot-logs-template"
apply_json "$DIR/ism_policy.json"     "$OPENSEARCH_URL/_plugins/_ism/policies/hot-logs-retention"

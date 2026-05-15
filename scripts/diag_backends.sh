#!/usr/bin/env bash
# Run on bench-driver: prints row counts in every backend so you can
# verify whether the OTel Collector ingest actually delivered data.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck disable=SC1090
source "$ROOT/.env.bench"
set +a

export PATH="$PATH:/usr/local/go/bin:$HOME/ydb/bin:$HOME/go/bin"
YC_CA="${YC_CA:-/etc/ssl/yandex/CA.pem}"
CH_HOST_ONLY="${CLICKHOUSE_ADDR%:*}"
OS_HOST_ONLY="${OPENSEARCH_ADDR%:*}"

echo "================== ClickHouse =================="
for table in hot_logs_base hot_logs_bloom; do
    n=$(curl -sS --cacert "$YC_CA" --user "bench:$CLICKHOUSE_PASSWORD" \
            --data "SELECT count() FROM bench.${table}" \
            "https://${CH_HOST_ONLY}:8443/" || echo "ERR")
    echo "  $table: $n rows"
done
echo
echo "  earliest+latest timestamp in hot_logs_base:"
curl -sS --cacert "$YC_CA" --user "bench:$CLICKHOUSE_PASSWORD" \
    --data "SELECT min(timestamp), max(timestamp), count(DISTINCT service_name) FROM bench.hot_logs_base FORMAT TabSeparated" \
    "https://${CH_HOST_ONLY}:8443/" \
    | sed 's/^/    /'
echo
echo "  distinct services:"
curl -sS --cacert "$YC_CA" --user "bench:$CLICKHOUSE_PASSWORD" \
    --data "SELECT service_name, count() FROM bench.hot_logs_base GROUP BY service_name FORMAT TabSeparated" \
    "https://${CH_HOST_ONLY}:8443/" \
    | sed 's/^/    /'

echo
echo "================== OpenSearch =================="
n=$(curl -sS --cacert "$YC_CA" -u "admin:$OPENSEARCH_PASSWORD" \
        "https://${OS_HOST_ONLY}:9200/hot-logs*/_count" | jq -r '.count // "ERR"')
echo "  hot-logs*: $n rows"
echo
echo "  index list:"
curl -sS --cacert "$YC_CA" -u "admin:$OPENSEARCH_PASSWORD" \
    "https://${OS_HOST_ONLY}:9200/_cat/indices/hot-logs*?v" \
    | sed 's/^/    /'

echo
echo "================== YDB =================="
YDB_HOST_ENDPOINT="${YDB_ENDPOINT%%/\?*}"
ydb --endpoint "$YDB_HOST_ENDPOINT" --database "$YDB_DATABASE" \
    --ca-file "$YC_CA" --use-metadata-credentials \
    yql -s 'SELECT count(*) AS rows FROM hot_logs;' 2>&1 | sed 's/^/  /' || true

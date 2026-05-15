-- Hot-logs benchmark — ClickHouse DDL.
--
-- Two table variants are created so the driver can compare a "no skip
-- index" baseline (C-base) against a tokenbf_v1 stack-index variant
-- (C-bloom). Both share identical ORDER BY / TTL clauses so the only
-- variable is the secondary index.

CREATE DATABASE IF NOT EXISTS bench;

CREATE TABLE IF NOT EXISTS bench.hot_logs_base
(
    timestamp        DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(3)),
    severity_text    LowCardinality(String),
    severity_number  UInt8,
    service_name     LowCardinality(String),
    service_version  LowCardinality(String),
    host_name        LowCardinality(String),
    trace_id         String               CODEC(ZSTD(3)),
    span_id          String               CODEC(ZSTD(3)),
    request_id       String               CODEC(ZSTD(3)),
    http_method      LowCardinality(String),
    http_status_code UInt16,
    body             String               CODEC(ZSTD(3)),
    stacktrace       String               CODEC(ZSTD(3))
)
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (service_name, severity_text, timestamp)
TTL timestamp + INTERVAL 7 DAY DELETE
SETTINGS
    index_granularity   = 8192,
    ttl_only_drop_parts = 1;

CREATE TABLE IF NOT EXISTS bench.hot_logs_bloom
(
    timestamp        DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(3)),
    severity_text    LowCardinality(String),
    severity_number  UInt8,
    service_name     LowCardinality(String),
    service_version  LowCardinality(String),
    host_name        LowCardinality(String),
    trace_id         String               CODEC(ZSTD(3)),
    span_id          String               CODEC(ZSTD(3)),
    request_id       String               CODEC(ZSTD(3)),
    http_method      LowCardinality(String),
    http_status_code UInt16,
    body             String               CODEC(ZSTD(3)),
    stacktrace       String               CODEC(ZSTD(3))
)
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (service_name, severity_text, timestamp)
TTL timestamp + INTERVAL 7 DAY DELETE
SETTINGS
    index_granularity   = 8192,
    ttl_only_drop_parts = 1;

ALTER TABLE bench.hot_logs_bloom
    ADD INDEX IF NOT EXISTS idx_body_tokens  body       TYPE tokenbf_v1(32768, 3, 42) GRANULARITY 4,
    ADD INDEX IF NOT EXISTS idx_stack_tokens stacktrace TYPE tokenbf_v1(65536, 3, 42) GRANULARITY 4;

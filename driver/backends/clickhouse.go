package backends

import (
	"context"
	"crypto/tls"
	"fmt"
	"strings"
	"time"

	"github.com/ClickHouse/clickhouse-go/v2"
	"github.com/ClickHouse/clickhouse-go/v2/lib/driver"
)

// ClickHouseBackend wraps a clickhouse-go connection. The Table field
// selects which schema variant the driver targets — `hot_logs_base`
// for the no-skip-index baseline or `hot_logs_bloom` for the
// tokenbf_v1 variant. The runner instantiates one of each and
// reports them as separate "system" labels in the JSONL output.
type ClickHouseBackend struct {
	conn  driver.Conn
	label string
	Table string
}

// CHConfig holds connection parameters.
type CHConfig struct {
	Addr     string // host:port (e.g. "rc1a-xxx.mdb.yandexcloud.net:9440")
	Database string
	Username string
	Password string
	TLS      bool
	Table    string // "hot_logs_base" or "hot_logs_bloom"
	Label    string // free-form: "clickhouse-base" / "clickhouse-bloom"
}

// NewClickHouseBackend dials and pings the cluster.
func NewClickHouseBackend(ctx context.Context, c CHConfig) (*ClickHouseBackend, error) {
	opts := &clickhouse.Options{
		Addr: []string{c.Addr},
		Auth: clickhouse.Auth{
			Database: c.Database,
			Username: c.Username,
			Password: c.Password,
		},
		DialTimeout:     5 * time.Second,
		ConnMaxLifetime: 30 * time.Minute,
		Compression:     &clickhouse.Compression{Method: clickhouse.CompressionLZ4},
	}
	if c.TLS {
		opts.TLS = &tls.Config{MinVersion: tls.VersionTLS12}
	}
	conn, err := clickhouse.Open(opts)
	if err != nil {
		return nil, fmt.Errorf("open clickhouse: %w", err)
	}
	if err := conn.Ping(ctx); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("ping clickhouse: %w", err)
	}
	return &ClickHouseBackend{conn: conn, label: c.Label, Table: c.Table}, nil
}

func (b *ClickHouseBackend) Name() string { return b.label }

func (b *ClickHouseBackend) Close() error { return b.conn.Close() }

// Execute runs the query and iterates the entire result set so that
// the elapsed measurement is true end-to-end.
func (b *ClickHouseBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
	sql, args := b.buildQuery(q)
	start := time.Now()
	rows, err := b.conn.Query(ctx, sql, args...)
	if err != nil {
		return QueryResult{}, err
	}
	defer rows.Close()

	// rows.Next() pulls block-by-block from the server, which is what
	// we need for end-to-end timing. We deliberately do NOT call
	// Scan() — clickhouse-go v2 doesn't support scanning Datetime64
	// into a generic []any, and we don't need the values, only the
	// network round-trip cost of pulling them.
	var count int64
	for rows.Next() {
		count++
	}
	if err := rows.Err(); err != nil {
		return QueryResult{}, err
	}
	elapsed := time.Since(start)

	// clickhouse-go v2's Rows interface does not expose server-side
	// stats. Server elapsed / rows scanned are populated post-hoc from
	// system.query_log by the analysis pipeline.
	return QueryResult{
		RowsReturned:  count,
		ClientElapsed: elapsed,
	}, nil
}

// Column names match what the OTel ClickHouse exporter auto-creates:
//   Timestamp           DateTime64
//   ServiceName         LowCardinality(String)
//   SeverityText        LowCardinality(String)
//   Body                String
//   LogAttributes       Map(LowCardinality(String), String)
//     -> stacktrace at LogAttributes['exception.stacktrace']
//     -> trace_id   at LogAttributes['trace_id']
//     -> request_id at LogAttributes['request_id']
func (b *ClickHouseBackend) buildQuery(q Query) (string, []any) {
	switch q.Pattern {
	case Q1, Q4:
		attrKey := q.IDField
		if q.Pattern == Q4 {
			attrKey = "trace_id"
		}
		return fmt.Sprintf(`
			SELECT Timestamp, SeverityText, ServiceName, Body
			FROM %s
			WHERE ServiceName = ?
			  AND LogAttributes[?] = ?
			  AND Timestamp >= ? AND Timestamp <= ?
			ORDER BY Timestamp
			LIMIT ?`, b.Table),
			[]any{q.Service, attrKey, q.IDValue, q.TimeFrom, q.TimeTo, q.Limit}
	case Q2:
		predicate := "LogAttributes['exception.stacktrace'] LIKE ?"
		val := "%" + q.Substring + "%"
		// hasToken only works on single tokens (no whitespace / separators).
		if b.Table == "hot_logs_bloom" && !strings.ContainsAny(q.Substring, " \t\n") {
			predicate = "hasToken(LogAttributes['exception.stacktrace'], ?)"
			val = q.Substring
		}
		return fmt.Sprintf(`
			SELECT Timestamp, SeverityText, ServiceName, Body
			FROM %s
			WHERE ServiceName = ?
			  AND %s
			  AND Timestamp >= ? AND Timestamp <= ?
			LIMIT ?`, b.Table, predicate),
			[]any{q.Service, val, q.TimeFrom, q.TimeTo, q.Limit}
	case Q3:
		return fmt.Sprintf(`
			SELECT Timestamp, SeverityText, ServiceName, Body
			FROM %s
			WHERE ServiceName = ?
			  AND SeverityText = 'ERROR'
			  AND Timestamp >= ? AND Timestamp <= ?
			LIMIT ?`, b.Table),
			[]any{q.Service, q.TimeFrom, q.TimeTo, q.Limit}
	}
	panic(fmt.Sprintf("unknown pattern %q", q.Pattern))
}

// DropCache clears the three caches that affect query latency.
func (b *ClickHouseBackend) DropCache(ctx context.Context) error {
	for _, q := range []string{
		"SYSTEM DROP MARK CACHE",
		"SYSTEM DROP UNCOMPRESSED CACHE",
		"SYSTEM DROP QUERY CACHE",
	} {
		if err := b.conn.Exec(ctx, q); err != nil {
			return fmt.Errorf("clickhouse drop cache %q: %w", q, err)
		}
	}
	return nil
}

// StorageStats reads system.parts to compute on-disk size for the table.
func (b *ClickHouseBackend) StorageStats(ctx context.Context) (StorageStats, error) {
	row := b.conn.QueryRow(ctx, `
		SELECT sum(data_compressed_bytes), sum(data_uncompressed_bytes), sum(bytes_on_disk)
		FROM system.parts
		WHERE active AND table = ?`, b.Table)
	var compressed, uncompressed, total int64
	if err := row.Scan(&compressed, &uncompressed, &total); err != nil {
		return StorageStats{}, err
	}
	ratio := 0.0
	if compressed > 0 {
		ratio = float64(uncompressed) / float64(compressed)
	}
	return StorageStats{
		BytesData:        compressed,
		BytesIndex:       total - compressed,
		BytesTotal:       total,
		CompressionRatio: ratio,
	}, nil
}

// IngestStats samples system.metrics to estimate ingest throughput.
// The accurate value is computed externally from generator-side rates;
// this is a sanity probe.
func (b *ClickHouseBackend) IngestStats(ctx context.Context) (IngestStats, error) {
	row := b.conn.QueryRow(ctx, `
		SELECT value FROM system.events WHERE event = 'InsertedRows'`)
	var inserted uint64
	if err := row.Scan(&inserted); err != nil {
		return IngestStats{}, err
	}
	return IngestStats{}, nil
}

// HealthCheck pings the cluster.
func (b *ClickHouseBackend) HealthCheck(ctx context.Context) error {
	return b.conn.Ping(ctx)
}

// Compile-time interface check.
var _ LogBackend = (*ClickHouseBackend)(nil)

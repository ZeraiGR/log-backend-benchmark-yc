package backends

import (
	"context"
	"fmt"
	"hash/fnv"
	"path"
	"time"

	"github.com/ydb-platform/ydb-go-sdk/v3"
	"github.com/ydb-platform/ydb-go-sdk/v3/table"
	"github.com/ydb-platform/ydb-go-sdk/v3/table/result/named"
	"github.com/ydb-platform/ydb-go-sdk/v3/table/types"
	yc "github.com/ydb-platform/ydb-go-yc"
)

// YDBBackend issues YQL queries through the Go SDK. The schema lives
// at <db>/<Table>; secondary indices for request_id and trace_id are
// provisioned by schemas/ydb/hot_logs.yql.
type YDBBackend struct {
	db    *ydb.Driver
	table string
	label string
}

// YDBConfig holds connection params.
type YDBConfig struct {
	Endpoint string // grpcs://host:2135/?database=/ru-central1/<id>
	Table    string
	Label    string
}

func NewYDBBackend(ctx context.Context, c YDBConfig) (*YDBBackend, error) {
	// Authenticate via the VM's attached service account from instance
	// metadata; ship the YC internal CA so TLS verification works even
	// when the system trust store doesn't have it.
	db, err := ydb.Open(ctx, c.Endpoint,
		yc.WithInternalCA(),
		yc.WithMetadataCredentials(),
	)
	if err != nil {
		return nil, fmt.Errorf("ydb open: %w", err)
	}
	b := &YDBBackend{db: db, table: c.Table, label: c.Label}
	if err := b.HealthCheck(ctx); err != nil {
		_ = db.Close(ctx)
		return nil, err
	}
	return b, nil
}

func (b *YDBBackend) Name() string { return b.label }

func (b *YDBBackend) Close() error {
	ctx, c := context.WithTimeout(context.Background(), 5*time.Second)
	defer c()
	return b.db.Close(ctx)
}

func (b *YDBBackend) HealthCheck(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return b.db.Table().Do(ctx, func(ctx context.Context, s table.Session) error {
		_, _, err := s.Execute(ctx, table.SerializableReadWriteTxControl(),
			"SELECT 1;", nil)
		return err
	})
}

// shardID matches the function used by the writer; queries that
// constrain on shard_id must compute the same value or scan all
// 64 partitions.
func shardID(svc string) uint8 {
	h := fnv.New32a()
	_, _ = h.Write([]byte(svc))
	return uint8(h.Sum32() % 64)
}

func bucketRange(from, to time.Time) (uint32, uint32) {
	return uint32(from.Unix() / 3600), uint32(to.Unix() / 3600)
}

func (b *YDBBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
	yql, params := b.buildQuery(q)
	tablePath := path.Join(b.db.Name(), b.table)
	yql = fmt.Sprintf("PRAGMA TablePathPrefix(%q);\n%s", path.Dir(tablePath), yql)
	_ = tablePath

	// Q1 and Q4 query through GLOBAL ASYNC secondary indices
	// (`VIEW idx_request_id` / `VIEW idx_trace_id`). YDB only allows
	// reads through async-index tables under StaleRO isolation — under
	// OnlineRO it returns PRECONDITION_FAILED (code 400120, issue 2029).
	// Q2 and Q3 scan the primary table directly, so OnlineRO is fine.
	txc := table.OnlineReadOnlyTxControl()
	if q.Pattern == Q1 || q.Pattern == Q4 {
		txc = table.StaleReadOnlyTxControl()
	}

	start := time.Now()
	var rowsReturned int64
	err := b.db.Table().Do(ctx, func(ctx context.Context, s table.Session) error {
		_, res, err := s.Execute(ctx, txc, yql, params)
		if err != nil {
			return err
		}
		defer res.Close()
		for res.NextResultSet(ctx) {
			for res.NextRow() {
				// Skip column scan to keep latency comparable to other backends:
				// ScanNamed forces materialisation of the row, matching the
				// rows.Next() loop in clickhouse.go and the io.ReadAll in opensearch.go.
				var ts time.Time
				_ = res.ScanNamed(named.OptionalWithDefault("timestamp", &ts))
				rowsReturned++
			}
		}
		return res.Err()
	})
	elapsed := time.Since(start)
	if err != nil {
		return QueryResult{}, err
	}
	return QueryResult{
		RowsReturned:  rowsReturned,
		ClientElapsed: elapsed,
	}, nil
}

func (b *YDBBackend) buildQuery(q Query) (string, *table.QueryParameters) {
	bucketFrom, bucketTo := bucketRange(q.TimeFrom, q.TimeTo)
	switch q.Pattern {
	case Q1:
		// request_id has a global secondary index — VIEW it.
		yql := fmt.Sprintf(`
			DECLARE $req_id AS Utf8;
			DECLARE $svc    AS Utf8;
			DECLARE $from   AS Timestamp;
			DECLARE $to     AS Timestamp;
			DECLARE $lim    AS Uint64;
			SELECT timestamp, severity_text, service_name, trace_id,
			       request_id, body, stacktrace
			FROM %s VIEW idx_request_id
			WHERE request_id = $req_id
			  AND service_name = $svc
			  AND timestamp BETWEEN $from AND $to
			ORDER BY timestamp
			LIMIT $lim;`, b.table)
		return yql, table.NewQueryParameters(
			table.ValueParam("$req_id", types.UTF8Value(q.IDValue)),
			table.ValueParam("$svc", types.UTF8Value(q.Service)),
			table.ValueParam("$from", types.TimestampValueFromTime(q.TimeFrom)),
			table.ValueParam("$to", types.TimestampValueFromTime(q.TimeTo)),
			table.ValueParam("$lim", types.Uint64Value(uint64(q.Limit))),
		)
	case Q4:
		yql := fmt.Sprintf(`
			DECLARE $tid  AS Utf8;
			DECLARE $svc  AS Utf8;
			DECLARE $from AS Timestamp;
			DECLARE $to   AS Timestamp;
			DECLARE $lim  AS Uint64;
			SELECT timestamp, severity_text, service_name, trace_id,
			       request_id, body, stacktrace
			FROM %s VIEW idx_trace_id
			WHERE trace_id = $tid
			  AND service_name = $svc
			  AND timestamp BETWEEN $from AND $to
			ORDER BY timestamp
			LIMIT $lim;`, b.table)
		return yql, table.NewQueryParameters(
			table.ValueParam("$tid", types.UTF8Value(q.IDValue)),
			table.ValueParam("$svc", types.UTF8Value(q.Service)),
			table.ValueParam("$from", types.TimestampValueFromTime(q.TimeFrom)),
			table.ValueParam("$to", types.TimestampValueFromTime(q.TimeTo)),
			table.ValueParam("$lim", types.Uint64Value(uint64(q.Limit))),
		)
	case Q2, Q3:
		// No index covers Q2/Q3. Constrain on shard_id+bucket_ts (PK
		// prefix) and add the predicate; YDB will partition-prune.
		shard := shardID(q.Service)
		predicate := "severity_text = 'ERROR'"
		if q.Pattern == Q2 {
			predicate = "String::Contains(stacktrace, $needle)"
		}
		yql := fmt.Sprintf(`
			DECLARE $shard  AS Uint8;
			DECLARE $b_from AS Uint32;
			DECLARE $b_to   AS Uint32;
			DECLARE $svc    AS Utf8;
			DECLARE $from   AS Timestamp;
			DECLARE $to     AS Timestamp;
			DECLARE $lim    AS Uint64;
			%s
			SELECT timestamp, severity_text, service_name, body, stacktrace
			FROM %s
			WHERE shard_id = $shard
			  AND bucket_ts BETWEEN $b_from AND $b_to
			  AND service_name = $svc
			  AND timestamp BETWEEN $from AND $to
			  AND %s
			LIMIT $lim;`,
			needleDecl(q.Pattern), b.table, predicate)
		params := []table.ParameterOption{
			table.ValueParam("$shard", types.Uint8Value(shard)),
			table.ValueParam("$b_from", types.Uint32Value(bucketFrom)),
			table.ValueParam("$b_to", types.Uint32Value(bucketTo)),
			table.ValueParam("$svc", types.UTF8Value(q.Service)),
			table.ValueParam("$from", types.TimestampValueFromTime(q.TimeFrom)),
			table.ValueParam("$to", types.TimestampValueFromTime(q.TimeTo)),
			table.ValueParam("$lim", types.Uint64Value(uint64(q.Limit))),
		}
		if q.Pattern == Q2 {
			params = append(params, table.ValueParam("$needle", types.UTF8Value(q.Substring)))
		}
		return yql, table.NewQueryParameters(params...)
	}
	panic(fmt.Sprintf("unknown pattern %q", q.Pattern))
}

func needleDecl(p QueryPattern) string {
	if p == Q2 {
		return "DECLARE $needle AS Utf8;"
	}
	return ""
}

// DropCache for YDB: there is no operator-facing cache flush.
// The closest equivalent is to wait for cold reads against a fresh
// shard. The driver simply returns nil and relies on OS page cache
// drop performed by the runner before each cold scenario.
func (b *YDBBackend) DropCache(_ context.Context) error { return nil }

func (b *YDBBackend) StorageStats(_ context.Context) (StorageStats, error) {
	return StorageStats{}, nil
}

func (b *YDBBackend) IngestStats(_ context.Context) (IngestStats, error) {
	return IngestStats{}, nil
}

var _ LogBackend = (*YDBBackend)(nil)

package internal

import (
	"context"
	"fmt"
	"path"
	"time"

	"github.com/ydb-platform/ydb-go-sdk/v3"
	yc "github.com/ydb-platform/ydb-go-yc"
	"github.com/ydb-platform/ydb-go-sdk/v3/table"
	"github.com/ydb-platform/ydb-go-sdk/v3/table/types"
)

// Writer wraps a YDB driver and persists records via BulkUpsert,
// the highest-throughput write path the SDK exposes.
type Writer struct {
	db    *ydb.Driver
	table string
}

// NewWriter dials YDB at `endpoint` (grpcs://...) and verifies the
// database is reachable. The endpoint follows the SDK convention:
// "grpcs://host:2135/?database=/ru-central1/<id>".
func NewWriter(ctx context.Context, endpoint, tableName string) (*Writer, error) {
	// Authenticate via the VM's attached service account fetched from
	// the YC instance metadata endpoint. Without an explicit
	// credentials option the SDK falls back to "Anonymous", which is
	// rejected by managed YDB clusters.
	db, err := ydb.Open(ctx, endpoint, yc.WithInternalCA(), yc.WithMetadataCredentials())
	if err != nil {
		return nil, fmt.Errorf("open ydb: %w", err)
	}
	w := &Writer{db: db, table: tableName}
	if err := w.ping(ctx); err != nil {
		_ = db.Close(ctx)
		return nil, err
	}
	return w, nil
}

func (w *Writer) ping(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return w.db.Table().Do(ctx, func(ctx context.Context, s table.Session) error {
		_, _, err := s.Execute(ctx, table.SerializableReadWriteTxControl(),
			"SELECT 1;", nil)
		return err
	})
}

// Close releases SDK resources.
func (w *Writer) Close(ctx context.Context) error { return w.db.Close(ctx) }

// Write performs one BulkUpsert with the supplied records.
func (w *Writer) Write(ctx context.Context, recs []Record) error {
	if len(recs) == 0 {
		return nil
	}
	rows := make([]types.Value, 0, len(recs))
	for _, r := range recs {
		rows = append(rows, types.StructValue(
			types.StructFieldValue("shard_id", types.Uint8Value(r.ShardID)),
			types.StructFieldValue("bucket_ts", types.Uint32Value(r.BucketTS)),
			types.StructFieldValue("timestamp", types.TimestampValueFromTime(r.Timestamp)),
			types.StructFieldValue("log_id", types.UTF8Value(r.LogID)),
			types.StructFieldValue("severity_text", types.UTF8Value(r.SeverityText)),
			types.StructFieldValue("severity_number", types.Uint8Value(r.SeverityNumber)),
			types.StructFieldValue("service_name", types.UTF8Value(r.ServiceName)),
			types.StructFieldValue("service_version", types.UTF8Value(r.ServiceVersion)),
			types.StructFieldValue("host_name", types.UTF8Value(r.HostName)),
			types.StructFieldValue("trace_id", types.UTF8Value(r.TraceID)),
			types.StructFieldValue("span_id", types.UTF8Value(r.SpanID)),
			types.StructFieldValue("request_id", types.UTF8Value(r.RequestID)),
			types.StructFieldValue("http_method", types.UTF8Value(r.HTTPMethod)),
			types.StructFieldValue("http_status_code", types.Uint16Value(r.HTTPStatusCode)),
			types.StructFieldValue("body", types.UTF8Value(r.Body)),
			types.StructFieldValue("stacktrace", types.UTF8Value(r.Stacktrace)),
		))
	}
	tablePath := path.Join(w.db.Name(), w.table)
	return w.db.Table().Do(ctx, func(ctx context.Context, s table.Session) error {
		return s.BulkUpsert(ctx, tablePath, types.ListValue(rows...))
	})
}

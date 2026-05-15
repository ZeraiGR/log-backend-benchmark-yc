package internal

import (
	"time"

	"github.com/google/uuid"
)

// Record is the in-memory shape that the writer turns into YDB rows.
// It mirrors the schema declared in schemas/ydb/hot_logs.yql.
type Record struct {
	ShardID        uint8
	BucketTS       uint32
	Timestamp      time.Time
	LogID          string
	SeverityText   string
	SeverityNumber uint8
	ServiceName    string
	ServiceVersion string
	HostName       string
	TraceID        string
	SpanID         string
	RequestID      string
	HTTPMethod     string
	HTTPStatusCode uint16
	Body           string
	Stacktrace     string
}

// NewRecord assigns shard/bucket/log_id deterministically from
// service+timestamp; LogID uses UUIDv4. ServiceName is populated from
// the same `svc` argument so queries that filter by service work.
func NewRecord(svc string, ts time.Time) Record {
	return Record{
		ShardID:     ShardID(svc),
		BucketTS:    BucketTS(ts),
		Timestamp:   ts,
		LogID:       uuid.NewString(),
		ServiceName: svc,
	}
}

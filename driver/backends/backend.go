// Package backends defines the LogBackend abstraction used by the
// runner to drive any of the four target systems uniformly.
package backends

import (
	"context"
	"time"
)

// QueryPattern enumerates the four canonical workloads from §3.5.
type QueryPattern string

const (
	Q1 QueryPattern = "Q1" // ID lookup
	Q2 QueryPattern = "Q2" // substring in stacktrace
	Q3 QueryPattern = "Q3" // structured filter (severity)
	Q4 QueryPattern = "Q4" // correlation by trace_id
)

// Query is a system-neutral parameterisation of a query.
type Query struct {
	Pattern   QueryPattern
	TimeFrom  time.Time
	TimeTo    time.Time
	Service   string
	IDField   string
	IDValue   string
	Substring string
	Limit     int
}

// QueryResult carries everything the runner needs to compare systems.
type QueryResult struct {
	RowsReturned  int64
	RowsScanned   int64
	BytesRead     int64
	ServerElapsed time.Duration
	ClientElapsed time.Duration
	RawResponse   []byte
}

// StorageStats reports the on-disk footprint of the dataset, used
// for the storage-efficiency hypothesis (H4).
type StorageStats struct {
	BytesData      int64
	BytesIndex     int64
	BytesTotal     int64
	CompressionRatio float64
}

// IngestStats reports the throughput and lag observed on the write path.
type IngestStats struct {
	RecordsPerSecond float64
	BytesPerSecond   float64
	IngestLag        time.Duration
}

// LogBackend is the universal interface. Every system implements it.
// Adding a new system means writing a new file in this package; no
// changes are needed in runner/, scenarios/ or metrics/.
type LogBackend interface {
	Name() string
	Execute(ctx context.Context, q Query) (QueryResult, error)
	DropCache(ctx context.Context) error
	StorageStats(ctx context.Context) (StorageStats, error)
	IngestStats(ctx context.Context) (IngestStats, error)
	HealthCheck(ctx context.Context) error
	Close() error
}

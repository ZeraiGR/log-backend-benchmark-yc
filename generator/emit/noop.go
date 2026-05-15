package emit

import (
	"context"
	"sync/atomic"

	"github.com/kagruzdev/hot-logs-bench/generator/model"
)

// NoopEmitter discards records and returns the record to the pool.
// Useful for benchmarking the generator itself in isolation.
type NoopEmitter struct {
	count int64
}

// NewNoopEmitter returns a new no-op emitter.
func NewNoopEmitter() *NoopEmitter { return &NoopEmitter{} }

func (e *NoopEmitter) Emit(_ context.Context, rec *model.LogRecord) error {
	atomic.AddInt64(&e.count, 1)
	model.ReleaseRecord(rec)
	return nil
}

func (e *NoopEmitter) Flush(_ context.Context) error { return nil }
func (e *NoopEmitter) Close(_ context.Context) error { return nil }

// Count returns the number of records dropped.
func (e *NoopEmitter) Count() int64 { return atomic.LoadInt64(&e.count) }

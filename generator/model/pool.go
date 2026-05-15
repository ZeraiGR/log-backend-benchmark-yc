package model

import "sync"

// recordPool reuses LogRecord allocations to keep the generator
// hot path allocation-free at multi-hundred-thousand-rps throughput.
var recordPool = sync.Pool{
	New: func() any { return &LogRecord{} },
}

// AcquireRecord returns a zeroed LogRecord from the pool.
func AcquireRecord() *LogRecord {
	r := recordPool.Get().(*LogRecord)
	r.Reset()
	return r
}

// ReleaseRecord returns a record to the pool. Caller must not retain
// references after release.
func ReleaseRecord(r *LogRecord) {
	if r == nil {
		return
	}
	recordPool.Put(r)
}

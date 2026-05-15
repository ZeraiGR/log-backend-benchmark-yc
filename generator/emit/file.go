package emit

import (
	"bufio"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/kagruzdev/hot-logs-bench/generator/model"
)

// jsonLine is the on-disk representation; deliberately uses the same
// snake_case field names that the OTLP/Loki/ClickHouse exporters
// later emit, so any downstream tool can consume the dataset directly.
type jsonLine struct {
	Timestamp      string `json:"timestamp"`
	SeverityText   string `json:"severity_text"`
	SeverityNumber uint8  `json:"severity_number"`
	ServiceName    string `json:"service_name"`
	ServiceVersion string `json:"service_version"`
	HostName       string `json:"host_name"`
	TraceID        string `json:"trace_id"`
	SpanID         string `json:"span_id"`
	RequestID      string `json:"request_id"`
	HTTPMethod     string `json:"http_method"`
	HTTPStatusCode uint16 `json:"http_status_code"`
	Body           string `json:"body"`
	Stacktrace     string `json:"stacktrace,omitempty"`
}

// FileEmitter serialises records as JSON lines, optionally gzipped.
// Used for offline dataset materialisation and for sanity-checking
// the generator without a backend.
type FileEmitter struct {
	mu     sync.Mutex
	w      *bufio.Writer
	gz     *gzip.Writer
	f      *os.File
	closed bool
}

// NewFileEmitter opens the output file. If `path` ends in .gz the
// stream is gzip-compressed.
func NewFileEmitter(path string) (*FileEmitter, error) {
	f, err := os.Create(path)
	if err != nil {
		return nil, fmt.Errorf("create %s: %w", path, err)
	}
	var w *bufio.Writer
	var gz *gzip.Writer
	if strings.HasSuffix(path, ".gz") {
		gz = gzip.NewWriter(f)
		w = bufio.NewWriterSize(gz, 1<<20)
	} else {
		w = bufio.NewWriterSize(f, 1<<20)
	}
	return &FileEmitter{w: w, gz: gz, f: f}, nil
}

func (e *FileEmitter) Emit(_ context.Context, rec *model.LogRecord) error {
	line := jsonLine{
		Timestamp:      rec.Timestamp.UTC().Format(time.RFC3339Nano),
		SeverityText:   rec.SeverityText,
		SeverityNumber: rec.SeverityNumber,
		ServiceName:    rec.ServiceName,
		ServiceVersion: rec.ServiceVersion,
		HostName:       rec.HostName,
		TraceID:        rec.TraceID,
		SpanID:         rec.SpanID,
		RequestID:      rec.RequestID,
		HTTPMethod:     rec.HTTPMethod,
		HTTPStatusCode: rec.HTTPStatusCode,
		Body:           rec.Body,
		Stacktrace:     rec.Stacktrace,
	}
	data, err := json.Marshal(line)
	if err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if _, err := e.w.Write(data); err != nil {
		return err
	}
	if err := e.w.WriteByte('\n'); err != nil {
		return err
	}
	model.ReleaseRecord(rec)
	return nil
}

func (e *FileEmitter) Flush(_ context.Context) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.flushLocked()
}

func (e *FileEmitter) flushLocked() error {
	if err := e.w.Flush(); err != nil {
		return err
	}
	if e.gz != nil {
		return e.gz.Flush()
	}
	return nil
}

func (e *FileEmitter) Close(_ context.Context) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return nil
	}
	e.closed = true
	if err := e.flushLocked(); err != nil {
		return err
	}
	var firstErr error
	if e.gz != nil {
		if err := e.gz.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if err := e.f.Close(); err != nil && firstErr == nil {
		firstErr = err
	}
	return firstErr
}

// Compile-time assertion that FileEmitter implements the interface.
var _ Emitter = (*FileEmitter)(nil)

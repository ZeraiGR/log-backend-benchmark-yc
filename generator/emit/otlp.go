package emit

import (
	"context"
	"fmt"
	"sync"
	"time"

	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	"github.com/kagruzdev/hot-logs-bench/generator/model"
)

// OTLPEmitter pushes records to an OpenTelemetry Collector via OTLP/gRPC.
// Records are batched both by size and by time to balance throughput
// against latency.
type OTLPEmitter struct {
	conn   *grpc.ClientConn
	client plogotlp.GRPCClient

	mu      sync.Mutex
	buf     []*model.LogRecord
	maxSize int

	flushInterval time.Duration

	stopCh chan struct{}
	wg     sync.WaitGroup
}

// OTLPOptions configures the emitter.
type OTLPOptions struct {
	Endpoint      string        // host:port of the collector
	BatchSize     int           // flush threshold; default 1000
	FlushInterval time.Duration // periodic flush; default 100ms
	Insecure      bool          // skip TLS; useful inside a private VPC
}

// NewOTLPEmitter dials the collector and starts the background flusher.
func NewOTLPEmitter(ctx context.Context, opts OTLPOptions) (*OTLPEmitter, error) {
	if opts.BatchSize <= 0 {
		opts.BatchSize = 1000
	}
	if opts.FlushInterval <= 0 {
		opts.FlushInterval = 100 * time.Millisecond
	}
	dialOpts := []grpc.DialOption{
		grpc.WithDefaultCallOptions(grpc.MaxCallSendMsgSize(64 * 1024 * 1024)),
	}
	if opts.Insecure {
		dialOpts = append(dialOpts, grpc.WithTransportCredentials(insecure.NewCredentials()))
	}
	conn, err := grpc.NewClient(opts.Endpoint, dialOpts...)
	if err != nil {
		return nil, fmt.Errorf("dial otlp endpoint %s: %w", opts.Endpoint, err)
	}
	e := &OTLPEmitter{
		conn:          conn,
		client:        plogotlp.NewGRPCClient(conn),
		maxSize:       opts.BatchSize,
		flushInterval: opts.FlushInterval,
		stopCh:        make(chan struct{}),
	}
	e.buf = make([]*model.LogRecord, 0, e.maxSize)
	e.wg.Add(1)
	go e.flusher()
	return e, nil
}

// Emit appends one record to the buffer; flushes when full.
func (e *OTLPEmitter) Emit(ctx context.Context, rec *model.LogRecord) error {
	e.mu.Lock()
	e.buf = append(e.buf, rec)
	full := len(e.buf) >= e.maxSize
	var batch []*model.LogRecord
	if full {
		batch = e.buf
		e.buf = make([]*model.LogRecord, 0, e.maxSize)
	}
	e.mu.Unlock()
	if batch != nil {
		return e.send(ctx, batch)
	}
	return nil
}

// Flush forces any buffered records out.
func (e *OTLPEmitter) Flush(ctx context.Context) error {
	e.mu.Lock()
	batch := e.buf
	e.buf = make([]*model.LogRecord, 0, e.maxSize)
	e.mu.Unlock()
	if len(batch) == 0 {
		return nil
	}
	return e.send(ctx, batch)
}

// Close stops the flusher, drains the buffer, then closes the connection.
func (e *OTLPEmitter) Close(ctx context.Context) error {
	close(e.stopCh)
	e.wg.Wait()
	if err := e.Flush(ctx); err != nil {
		return err
	}
	return e.conn.Close()
}

func (e *OTLPEmitter) flusher() {
	defer e.wg.Done()
	t := time.NewTicker(e.flushInterval)
	defer t.Stop()
	for {
		select {
		case <-e.stopCh:
			return
		case <-t.C:
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = e.Flush(ctx)
			cancel()
		}
	}
}

// send converts the batch into pdata Logs and ships it.
// One ResourceLogs is emitted per service so resource attributes are
// consistent for every record inside it.
func (e *OTLPEmitter) send(ctx context.Context, batch []*model.LogRecord) error {
	logs := plog.NewLogs()
	bySvc := groupByService(batch)
	for svc, recs := range bySvc {
		rl := logs.ResourceLogs().AppendEmpty()
		res := rl.Resource()
		res.Attributes().PutStr("service.name", svc)
		if len(recs) > 0 {
			res.Attributes().PutStr("service.version", recs[0].ServiceVersion)
			res.Attributes().PutStr("host.name", recs[0].HostName)
		}
		sl := rl.ScopeLogs().AppendEmpty()
		sl.Scope().SetName("hot-logs-bench/generator")
		for _, rec := range recs {
			lr := sl.LogRecords().AppendEmpty()
			lr.SetTimestamp(pcommon.NewTimestampFromTime(rec.Timestamp))
			lr.SetObservedTimestamp(pcommon.NewTimestampFromTime(rec.Timestamp))
			lr.SetSeverityText(rec.SeverityText)
			lr.SetSeverityNumber(plog.SeverityNumber(rec.SeverityNumber))
			lr.Body().SetStr(rec.Body)
			attrs := lr.Attributes()
			attrs.PutStr("trace_id", rec.TraceID)
			attrs.PutStr("span_id", rec.SpanID)
			attrs.PutStr("request_id", rec.RequestID)
			attrs.PutStr("http.method", rec.HTTPMethod)
			attrs.PutInt("http.status_code", int64(rec.HTTPStatusCode))
			if rec.Stacktrace != "" {
				attrs.PutStr("exception.stacktrace", rec.Stacktrace)
			}
		}
	}
	req := plogotlp.NewExportRequestFromLogs(logs)
	if _, err := e.client.Export(ctx, req); err != nil {
		// Records were already appended to the OTLP message; release pool
		// items regardless to avoid leaking on persistent backend errors.
		releaseAll(batch)
		return fmt.Errorf("otlp export: %w", err)
	}
	releaseAll(batch)
	return nil
}

func groupByService(batch []*model.LogRecord) map[string][]*model.LogRecord {
	m := make(map[string][]*model.LogRecord, 8)
	for _, r := range batch {
		m[r.ServiceName] = append(m[r.ServiceName], r)
	}
	return m
}

func releaseAll(batch []*model.LogRecord) {
	for _, r := range batch {
		model.ReleaseRecord(r)
	}
}

package model

import "time"

// LogRecord is the system-neutral representation of one log line.
// Fields mirror the OpenTelemetry Logs Data Model so that emitters
// can map them to OTLP, Loki labels, ClickHouse columns or YDB columns
// without information loss.
type LogRecord struct {
	Timestamp      time.Time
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

// Reset zeroes the record so it can be returned to a sync.Pool.
func (r *LogRecord) Reset() {
	r.Timestamp = time.Time{}
	r.SeverityText = ""
	r.SeverityNumber = 0
	r.ServiceName = ""
	r.ServiceVersion = ""
	r.HostName = ""
	r.TraceID = ""
	r.SpanID = ""
	r.RequestID = ""
	r.HTTPMethod = ""
	r.HTTPStatusCode = 0
	r.Body = ""
	r.Stacktrace = ""
}

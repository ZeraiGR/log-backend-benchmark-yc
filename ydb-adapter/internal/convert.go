package internal

import (
	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/plog"
)

// ConvertOTLP turns one plog.Logs into a slice of Records. It walks
// the ResourceLogs/ScopeLogs/LogRecords tree, lifts the OTLP
// attributes the experiment cares about and assembles a flat row.
func ConvertOTLP(logs plog.Logs) []Record {
	out := make([]Record, 0, logs.LogRecordCount())
	rls := logs.ResourceLogs()
	for i := 0; i < rls.Len(); i++ {
		rl := rls.At(i)
		resAttrs := rl.Resource().Attributes()
		svcName := stringAttr(resAttrs, "service.name", "unknown")
		svcVersion := stringAttr(resAttrs, "service.version", "")
		hostName := stringAttr(resAttrs, "host.name", "")
		sls := rl.ScopeLogs()
		for j := 0; j < sls.Len(); j++ {
			lrs := sls.At(j).LogRecords()
			for k := 0; k < lrs.Len(); k++ {
				lr := lrs.At(k)
				ts := lr.Timestamp().AsTime()
				if ts.IsZero() {
					ts = lr.ObservedTimestamp().AsTime()
				}
				rec := NewRecord(svcName, ts)
				rec.ServiceVersion = svcVersion
				rec.HostName = hostName
				rec.SeverityText = lr.SeverityText()
				rec.SeverityNumber = uint8(lr.SeverityNumber())
				rec.Body = lr.Body().AsString()
				attrs := lr.Attributes()
				rec.TraceID = stringAttr(attrs, "trace_id", lr.TraceID().String())
				rec.SpanID = stringAttr(attrs, "span_id", lr.SpanID().String())
				rec.RequestID = stringAttr(attrs, "request_id", "")
				rec.HTTPMethod = stringAttr(attrs, "http.method", "")
				rec.HTTPStatusCode = uint16(intAttr(attrs, "http.status_code", 0))
				rec.Stacktrace = stringAttr(attrs, "exception.stacktrace", "")
				out = append(out, rec)
			}
		}
	}
	return out
}

func stringAttr(m pcommon.Map, key, def string) string {
	v, ok := m.Get(key)
	if !ok {
		return def
	}
	return v.AsString()
}

func intAttr(m pcommon.Map, key string, def int64) int64 {
	v, ok := m.Get(key)
	if !ok {
		return def
	}
	return v.Int()
}

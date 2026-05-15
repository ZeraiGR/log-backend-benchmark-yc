package metrics

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sync"
)

// Reporter writes one JSONL record per Measurement.
type Reporter struct {
	mu  sync.Mutex
	w   io.Writer
	enc *json.Encoder
	f   *os.File
}

// NewReporter opens path for append; supply "-" to write to stdout.
func NewReporter(path string) (*Reporter, error) {
	if path == "-" || path == "" {
		return &Reporter{w: os.Stdout, enc: json.NewEncoder(os.Stdout)}, nil
	}
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	return &Reporter{w: f, enc: json.NewEncoder(f), f: f}, nil
}

// jsonRecord is the serialisable shape of one measurement row.
type jsonRecord struct {
	TS               string            `json:"ts"`
	System           string            `json:"system"`
	Scenario         string            `json:"scenario"`
	RunType          string            `json:"run_type"`
	RunIndex         int               `json:"run_index"`
	FactorSet        any               `json:"factor_set"`
	ClientElapsedMs  int64             `json:"client_elapsed_ms"`
	ServerElapsedMs  int64             `json:"server_elapsed_ms"`
	RowsReturned     int64             `json:"rows_returned"`
	RowsScanned      int64             `json:"rows_scanned"`
	BytesRead        int64             `json:"bytes_read"`
	QueryText        string            `json:"query_text,omitempty"`
	Env              map[string]string `json:"env,omitempty"`
	Err              string            `json:"err,omitempty"`
}

// Record serialises every measurement in res to its own line.
func (r *Reporter) Record(res *ScenarioResult) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	for i, m := range res.Measurements {
		line := jsonRecord{
			TS:              res.Timestamp.UTC().Format("2006-01-02T15:04:05.000Z07:00"),
			System:          res.System,
			Scenario:        res.Scenario,
			RunType:         string(res.RunType),
			RunIndex:        i,
			FactorSet: map[string]any{
				"name":         res.Factor.Name,
				"cardinality":  res.Factor.Cardinality,
				"volume_gb":    res.Factor.VolumeGB,
				"stack_freq":   res.Factor.StackFreq,
				"stack_lines":  res.Factor.StackLines,
			},
			ClientElapsedMs: m.ClientElapsed.Milliseconds(),
			ServerElapsedMs: m.ServerElapsed.Milliseconds(),
			RowsReturned:    m.RowsReturned,
			RowsScanned:     m.RowsScanned,
			BytesRead:       m.BytesRead,
			QueryText:       res.Query,
			Env:             res.Env,
			Err:             res.Err,
		}
		if err := r.enc.Encode(line); err != nil {
			return err
		}
	}
	return nil
}

// Close flushes and closes the underlying file (if any).
func (r *Reporter) Close() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.f != nil {
		return r.f.Close()
	}
	return nil
}

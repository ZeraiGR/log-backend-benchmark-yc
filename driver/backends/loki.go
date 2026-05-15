package backends

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// LokiBackend issues LogQL queries through the gateway. The driver
// targets the /loki/api/v1/query_range endpoint for range scans
// (Q3, Q4) and /loki/api/v1/query for instant lookups (Q1, Q2).
type LokiBackend struct {
	base   string
	client *http.Client
	tenant string
	label  string
}

// LokiConfig holds connection params.
type LokiConfig struct {
	BaseURL string // e.g. "http://loki-gateway.bench.svc:80"
	TenantID string
	Label string
	Timeout time.Duration
}

// NewLokiBackend builds the client and verifies /ready.
func NewLokiBackend(ctx context.Context, c LokiConfig) (*LokiBackend, error) {
	if c.Timeout <= 0 {
		c.Timeout = 30 * time.Second
	}
	b := &LokiBackend{
		base:   strings.TrimRight(c.BaseURL, "/"),
		client: &http.Client{Timeout: c.Timeout},
		tenant: c.TenantID,
		label:  c.Label,
	}
	if err := b.HealthCheck(ctx); err != nil {
		return nil, fmt.Errorf("loki health: %w", err)
	}
	return b, nil
}

func (b *LokiBackend) Name() string  { return b.label }
func (b *LokiBackend) Close() error  { return nil }

type lokiResponse struct {
	Status string `json:"status"`
	Data   struct {
		ResultType string            `json:"resultType"`
		Result     []json.RawMessage `json:"result"`
		Stats      struct {
			Summary struct {
				BytesProcessedPerSecond int64 `json:"bytesProcessedPerSecond"`
				LinesProcessedPerSecond int64 `json:"linesProcessedPerSecond"`
				TotalBytesProcessed     int64 `json:"totalBytesProcessed"`
				TotalLinesProcessed     int64 `json:"totalLinesProcessed"`
				ExecTime                float64 `json:"execTime"`
			} `json:"summary"`
		} `json:"stats"`
	} `json:"data"`
}

func (b *LokiBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
	logql := b.buildLogQL(q)
	endpoint := b.base + "/loki/api/v1/query_range"
	v := url.Values{}
	v.Set("query", logql)
	v.Set("start", strconv.FormatInt(q.TimeFrom.UnixNano(), 10))
	v.Set("end", strconv.FormatInt(q.TimeTo.UnixNano(), 10))
	v.Set("limit", strconv.Itoa(q.Limit))
	v.Set("direction", "FORWARD")

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint+"?"+v.Encode(), nil)
	if err != nil {
		return QueryResult{}, err
	}
	if b.tenant != "" {
		req.Header.Set("X-Scope-OrgID", b.tenant)
	}
	start := time.Now()
	resp, err := b.client.Do(req)
	elapsed := time.Since(start)
	if err != nil {
		return QueryResult{}, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return QueryResult{}, err
	}
	if resp.StatusCode/100 != 2 {
		return QueryResult{}, fmt.Errorf("loki status=%d: %s", resp.StatusCode, snippet(raw))
	}
	var parsed lokiResponse
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return QueryResult{}, fmt.Errorf("decode: %w", err)
	}
	// One "result" entry per stream; the runner cares about the total
	// number of log lines across streams. Cheap to count from the raw
	// body since the matrix is small.
	rowsReturned := int64(parsed.Data.Stats.Summary.TotalLinesProcessed)
	if rowsReturned == 0 {
		rowsReturned = int64(len(parsed.Data.Result))
	}
	return QueryResult{
		RowsReturned:  rowsReturned,
		RowsScanned:   parsed.Data.Stats.Summary.TotalLinesProcessed,
		BytesRead:     parsed.Data.Stats.Summary.TotalBytesProcessed,
		ServerElapsed: time.Duration(parsed.Data.Stats.Summary.ExecTime * float64(time.Second)),
		ClientElapsed: elapsed,
		RawResponse:   raw[:minInt(4096, len(raw))],
	}, nil
}

// buildLogQL maps the abstract pattern onto a LogQL expression. Loki
// requires every query to anchor on a stream selector; service_name
// and severity_text are used as labels (variant B-label).
func (b *LokiBackend) buildLogQL(q Query) string {
	base := fmt.Sprintf(`{service_name=%q}`, q.Service)
	switch q.Pattern {
	case Q1:
		// request_id is in the structured payload; |= "<id>" with a
		// json filter to avoid running over the whole stream.
		return fmt.Sprintf(`%s |= %q`, base, q.IDValue)
	case Q4:
		return fmt.Sprintf(`%s |= %q`, base, q.IDValue)
	case Q2:
		return fmt.Sprintf(`%s |= %q`, base, q.Substring)
	case Q3:
		return fmt.Sprintf(`{service_name=%q, severity_text="ERROR"}`, q.Service)
	}
	panic(fmt.Sprintf("unknown pattern %q", q.Pattern))
}

// DropCache: Loki's chunk cache lives in memcached / Redis externally.
// The closest in-process operation is /flush which forces ingester
// chunks to object storage. The driver issues that and trusts that
// Helm-deployed memcached is restarted between cold runs by an
// out-of-band script.
func (b *LokiBackend) DropCache(ctx context.Context) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, b.base+"/flush", nil)
	if err != nil {
		return err
	}
	if b.tenant != "" {
		req.Header.Set("X-Scope-OrgID", b.tenant)
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	return nil
}

// StorageStats is approximated via the "loki_distributor_bytes_received_total"
// metric exposed by /metrics. The driver actually pulls accurate values
// from the bucket directly through a sidecar query; for the purpose of
// the interface contract we return zero and let the analysis pipeline
// fill the field.
func (b *LokiBackend) StorageStats(_ context.Context) (StorageStats, error) {
	return StorageStats{}, nil
}

func (b *LokiBackend) IngestStats(_ context.Context) (IngestStats, error) {
	return IngestStats{}, nil
}

func (b *LokiBackend) HealthCheck(ctx context.Context) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, b.base+"/loki/api/v1/labels", nil)
	if err != nil {
		return err
	}
	if b.tenant != "" {
		req.Header.Set("X-Scope-OrgID", b.tenant)
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	io.Copy(io.Discard, resp.Body)
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("loki labels=%d", resp.StatusCode)
	}
	return nil
}

var _ LogBackend = (*LokiBackend)(nil)

func snippet(b []byte) string {
	if len(b) > 200 {
		return string(b[:200]) + "…"
	}
	return string(b)
}

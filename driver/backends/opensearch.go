package backends

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/opensearch-project/opensearch-go/v4"
	"github.com/opensearch-project/opensearch-go/v4/opensearchapi"
)

// OpenSearchBackend wraps the official Go client. It targets the
// hot-logs alias / wildcard so ISM rolloved indices are included.
type OpenSearchBackend struct {
	client *opensearchapi.Client
	index  string
	label  string
}

// OSConfig holds connection params.
type OSConfig struct {
	Addresses []string
	Username  string
	Password  string
	Index     string // base name; queries use "<index>*"
	Insecure  bool
	Label     string
}

// NewOpenSearchBackend builds the client and verifies the cluster reachable.
func NewOpenSearchBackend(ctx context.Context, c OSConfig) (*OpenSearchBackend, error) {
	cfg := opensearch.Config{
		Addresses: c.Addresses,
		Username:  c.Username,
		Password:  c.Password,
	}
	if c.Insecure {
		cfg.Transport = &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12},
		}
	}
	client, err := opensearchapi.NewClient(opensearchapi.Config{Client: cfg})
	if err != nil {
		return nil, fmt.Errorf("new opensearch client: %w", err)
	}
	b := &OpenSearchBackend{client: client, index: c.Index, label: c.Label}
	if err := b.HealthCheck(ctx); err != nil {
		return nil, fmt.Errorf("opensearch health: %w", err)
	}
	return b, nil
}

func (b *OpenSearchBackend) Name() string { return b.label }

func (b *OpenSearchBackend) Close() error { return nil }

type osSearchResponse struct {
	Took int `json:"took"`
	Hits struct {
		Total struct {
			Value int64 `json:"value"`
		} `json:"total"`
		Hits []json.RawMessage `json:"hits"`
	} `json:"hits"`
}

func (b *OpenSearchBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
	body := b.buildQuery(q)
	start := time.Now()
	resp, err := b.client.Search(ctx, &opensearchapi.SearchReq{
		Indices: []string{b.index + "*"},
		Body:    strings.NewReader(body),
		Params: opensearchapi.SearchParams{
			// TrackTotalHits is interface{}; the client formats it via
			// fmt.Sprintf("%v", ...). Pass a plain bool so the param
			// becomes "true", not "0xc000...".
			TrackTotalHits: true,
		},
	})
	elapsed := time.Since(start)
	if err != nil {
		return QueryResult{}, fmt.Errorf("opensearch search: %w", err)
	}
	if resp.Inspect().Response == nil {
		return QueryResult{}, fmt.Errorf("opensearch: empty response")
	}
	defer resp.Inspect().Response.Body.Close()
	raw, err := io.ReadAll(resp.Inspect().Response.Body)
	if err != nil {
		return QueryResult{}, fmt.Errorf("read body: %w", err)
	}
	var parsed osSearchResponse
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return QueryResult{}, fmt.Errorf("decode body: %w", err)
	}
	return QueryResult{
		RowsReturned:  int64(len(parsed.Hits.Hits)),
		RowsScanned:   parsed.Hits.Total.Value,
		BytesRead:     int64(len(raw)),
		ServerElapsed: time.Duration(parsed.Took) * time.Millisecond,
		ClientElapsed: elapsed,
		RawResponse:   raw[:minInt(4096, len(raw))],
	}, nil
}

// Field names below mirror what the OTel OpenSearch exporter v0.151 writes
// in its default "otel"-mapping mode. Exact-match fields are TEXT type
// with a `.keyword` subfield (created by OpenSearch's dynamic mapping);
// `term` queries on raw text don't match analyzed tokens, so we use the
// .keyword suffix for everything that needs exact match.
func (b *OpenSearchBackend) buildQuery(q Query) string {
	switch q.Pattern {
	case Q1, Q4:
		attrField := q.IDField
		if q.Pattern == Q4 {
			attrField = "trace_id"
		}
		osField := "attributes." + attrField + ".keyword"
		return fmt.Sprintf(`{
			"query": {"bool": {"filter": [
				{"term": {"resource.service.name.keyword": %q}},
				{"term": {%q: %q}},
				{"range": {"@timestamp": {"gte": %q, "lte": %q}}}
			]}},
			"size": %d,
			"sort": [{"@timestamp": "asc"}]
		}`, q.Service, osField, q.IDValue,
			q.TimeFrom.Format(time.RFC3339Nano),
			q.TimeTo.Format(time.RFC3339Nano), q.Limit)
	case Q2:
		// Substring search runs on the analyzed text field (no .keyword).
		return fmt.Sprintf(`{
			"query": {"bool": {"filter": [
				{"term": {"resource.service.name.keyword": %q}},
				{"match_phrase": {"attributes.exception.stacktrace": %q}},
				{"range": {"@timestamp": {"gte": %q, "lte": %q}}}
			]}},
			"size": %d
		}`, q.Service, q.Substring,
			q.TimeFrom.Format(time.RFC3339Nano),
			q.TimeTo.Format(time.RFC3339Nano), q.Limit)
	case Q3:
		return fmt.Sprintf(`{
			"query": {"bool": {"filter": [
				{"term": {"resource.service.name.keyword": %q}},
				{"term": {"severity.text.keyword": "ERROR"}},
				{"range": {"@timestamp": {"gte": %q, "lte": %q}}}
			]}},
			"size": %d
		}`, q.Service,
			q.TimeFrom.Format(time.RFC3339Nano),
			q.TimeTo.Format(time.RFC3339Nano), q.Limit)
	}
	panic(fmt.Sprintf("unknown pattern %q", q.Pattern))
}

func (b *OpenSearchBackend) DropCache(ctx context.Context) error {
	_, err := b.client.Indices.ClearCache(ctx, &opensearchapi.IndicesClearCacheReq{
		Indices: []string{b.index + "*"},
	})
	return err
}

// StorageStats sums primary store size and segment file size across
// matching indices.
func (b *OpenSearchBackend) StorageStats(ctx context.Context) (StorageStats, error) {
	resp, err := b.client.Indices.Stats(ctx, &opensearchapi.IndicesStatsReq{
		Indices: []string{b.index + "*"},
	})
	if err != nil {
		return StorageStats{}, err
	}
	defer resp.Inspect().Response.Body.Close()
	raw, _ := io.ReadAll(resp.Inspect().Response.Body)
	var v struct {
		All struct {
			Total struct {
				Store struct {
					SizeInBytes int64 `json:"size_in_bytes"`
				} `json:"store"`
				Segments struct {
					IndexWriterMemoryInBytes int64 `json:"index_writer_memory_in_bytes"`
				} `json:"segments"`
			} `json:"total"`
		} `json:"_all"`
	}
	_ = json.Unmarshal(raw, &v)
	return StorageStats{
		BytesData:  v.All.Total.Store.SizeInBytes,
		BytesIndex: v.All.Total.Segments.IndexWriterMemoryInBytes,
		BytesTotal: v.All.Total.Store.SizeInBytes + v.All.Total.Segments.IndexWriterMemoryInBytes,
	}, nil
}

func (b *OpenSearchBackend) IngestStats(ctx context.Context) (IngestStats, error) {
	return IngestStats{}, nil
}

func (b *OpenSearchBackend) HealthCheck(ctx context.Context) error {
	_, err := b.client.Cluster.Health(ctx, nil)
	return err
}

var _ LogBackend = (*OpenSearchBackend)(nil)

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

// Command driver is the benchmarking client. It connects to one or
// more backends, runs the configured scenarios and writes JSONL
// measurement records to disk.
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
	"github.com/kagruzdev/hot-logs-bench/driver/metrics"
	"github.com/kagruzdev/hot-logs-bench/driver/runner"
	"github.com/kagruzdev/hot-logs-bench/driver/scenarios"
	"github.com/kagruzdev/hot-logs-bench/driver/verify"
)

func main() {
	var (
		systemsFlag = flag.String("systems", "clickhouse-base,clickhouse-bloom,opensearch,loki,ydb",
			"comma-separated list of backends to run")
		scenarioFlag = flag.String("scenarios", "Q1,Q2,Q3,Q4",
			"comma-separated list of scenarios")
		factor = flag.String("factor", "default", "factor level label written into the JSONL output")
		warmup = flag.Int("warmup", 3, "warmup runs per hot scenario")
		measure = flag.Int("measure", 30, "measured runs per hot scenario")
		seed = flag.Int64("seed", 42, "RNG seed for system rotation order")
		runID = flag.String("run-id", "", "label for this run; defaults to current timestamp")
		out = flag.String("out", "results/bench.jsonl", "JSONL output file")
		// Verification only — runs equivalence then exits.
		verifyOnly = flag.Bool("verify-only", false, "run equivalence verification and exit")
		// Connection details.
		chAddr = flag.String("clickhouse-addr", os.Getenv("CLICKHOUSE_ADDR"), "ClickHouse host:port (TCP+TLS)")
		chDB   = flag.String("clickhouse-db", "bench", "ClickHouse database")
		chUser = flag.String("clickhouse-user", "bench", "ClickHouse user")
		chPass = flag.String("clickhouse-password", os.Getenv("CLICKHOUSE_PASSWORD"), "ClickHouse password")
		chTLS  = flag.Bool("clickhouse-tls", true, "use TLS for ClickHouse (false for local docker)")
		osAddr = flag.String("opensearch-addr", os.Getenv("OPENSEARCH_ADDR"), "OpenSearch base URL")
		osUser = flag.String("opensearch-user", "admin", "OpenSearch user")
		osPass = flag.String("opensearch-password", os.Getenv("OPENSEARCH_PASSWORD"), "OpenSearch password")
		osIndex = flag.String("opensearch-index", "hot-logs", "OpenSearch index name (wildcard appended)")
		lokiURL = flag.String("loki-url", os.Getenv("LOKI_URL"), "Loki gateway base URL")
		lokiTenant = flag.String("loki-tenant", "bench", "Loki X-Scope-OrgID tenant")
		ydbEndpoint = flag.String("ydb-endpoint", os.Getenv("YDB_ENDPOINT"), "YDB endpoint URL")
		ydbTable = flag.String("ydb-table", "hot_logs", "YDB table name")
		idPoolSize = flag.Int("id-pool-size", 100_000,
			"size of the trace_id/request_id pools the driver picks from. "+
				"Must equal the generator profile's *_id_cardinality so every pick "+
				"resolves to an ID that actually appears in the data.")
	)
	flag.Parse()

	if *runID == "" {
		*runID = time.Now().UTC().Format("20060102-150405")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	go func() { <-sig; cancel() }()

	wantSystems := splitCSV(*systemsFlag)
	wantScenarios := splitCSV(*scenarioFlag)

	systems, err := dialSystems(ctx, wantSystems, sysCfg{
		chAddr: *chAddr, chDB: *chDB, chUser: *chUser, chPass: *chPass,
		chTLS: *chTLS,
		osAddr: *osAddr, osUser: *osUser, osPass: *osPass, osIndex: *osIndex,
		lokiURL: *lokiURL, lokiTenant: *lokiTenant,
		ydbEndpoint: *ydbEndpoint, ydbTable: *ydbTable,
	})
	if err != nil {
		log.Fatalf("dial: %v", err)
	}
	defer closeAll(systems)

	now := time.Now().UTC()
	// Pool seeds must match the generator's per-pool offsets exactly,
	// otherwise the IDs the driver queries don't exist in the dataset.
	idPool := scenarios.NewIDPool(*idPoolSize, "req", *seed+scenarios.SeedOffsetRequest)
	traceIDPool := scenarios.NewIDPool(*idPoolSize, "trace", *seed+scenarios.SeedOffsetTrace)

	all := buildScenarios(wantScenarios, idPool, traceIDPool, now)

	if *verifyOnly {
		if err := verify.Equivalence(ctx, systems, all, 0.05); err != nil {
			log.Fatalf("verification failed: %v", err)
		}
		log.Println("verification OK")
		return
	}

	reporter, err := metrics.NewReporter(*out)
	if err != nil {
		log.Fatalf("reporter: %v", err)
	}
	defer reporter.Close()

	cfg := runner.DefaultConfig()
	cfg.WarmupRuns = *warmup
	cfg.MeasureRuns = *measure
	cfg.Seed = *seed

	env := map[string]string{
		"run_id": *runID,
		"factor": *factor,
	}

	r := runner.NewRunner(systems, cfg, reporter, env)
	if err := r.RunMatrix(ctx, all); err != nil {
		log.Fatalf("run matrix: %v", err)
	}
	log.Printf("done, results=%s", *out)
}

func splitCSV(s string) []string {
	out := []string{}
	for _, p := range strings.Split(s, ",") {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

type sysCfg struct {
	chAddr, chDB, chUser, chPass     string
	chTLS                            bool
	osAddr, osUser, osPass, osIndex  string
	lokiURL, lokiTenant              string
	ydbEndpoint, ydbTable            string
}

func dialSystems(ctx context.Context, want []string, c sysCfg) ([]backends.LogBackend, error) {
	out := make([]backends.LogBackend, 0, len(want))
	for _, name := range want {
		switch name {
		case "clickhouse-base":
			b, err := backends.NewClickHouseBackend(ctx, backends.CHConfig{
				Addr: c.chAddr, Database: c.chDB, Username: c.chUser, Password: c.chPass,
				TLS: c.chTLS, Table: "hot_logs_base", Label: "clickhouse-base",
			})
			if err != nil {
				return nil, err
			}
			out = append(out, b)
		case "clickhouse-bloom":
			b, err := backends.NewClickHouseBackend(ctx, backends.CHConfig{
				Addr: c.chAddr, Database: c.chDB, Username: c.chUser, Password: c.chPass,
				TLS: c.chTLS, Table: "hot_logs_bloom", Label: "clickhouse-bloom",
			})
			if err != nil {
				return nil, err
			}
			out = append(out, b)
		case "opensearch":
			b, err := backends.NewOpenSearchBackend(ctx, backends.OSConfig{
				Addresses: []string{c.osAddr},
				Username:  c.osUser, Password: c.osPass,
				Index: c.osIndex, Insecure: false, Label: "opensearch",
			})
			if err != nil {
				return nil, err
			}
			out = append(out, b)
		case "loki":
			b, err := backends.NewLokiBackend(ctx, backends.LokiConfig{
				BaseURL: c.lokiURL, TenantID: c.lokiTenant, Label: "loki",
			})
			if err != nil {
				return nil, err
			}
			out = append(out, b)
		case "ydb":
			b, err := backends.NewYDBBackend(ctx, backends.YDBConfig{
				Endpoint: c.ydbEndpoint, Table: c.ydbTable, Label: "ydb",
			})
			if err != nil {
				return nil, err
			}
			out = append(out, b)
		default:
			log.Printf("unknown system %q, skipping", name)
		}
	}
	if len(out) == 0 {
		return nil, errEmpty
	}
	return out, nil
}

var errEmpty = errString("no systems initialised")

type errString string

func (e errString) Error() string { return string(e) }

func closeAll(list []backends.LogBackend) {
	for _, b := range list {
		_ = b.Close()
	}
}

func buildScenarios(want []string, reqPool, tracePool *scenarios.IDPool, now time.Time) []scenarios.QueryScenario {
	out := make([]scenarios.QueryScenario, 0, len(want))
	for _, n := range want {
		switch n {
		case "Q1":
			out = append(out, scenarios.NewQ1Lookup("checkout", "request_id", reqPool, now))
		case "Q2":
			out = append(out, scenarios.NewQ2Substring("checkout", now))
		case "Q3":
			out = append(out, scenarios.NewQ3Filter("checkout", now))
		case "Q4":
			out = append(out, scenarios.NewQ4Correlation("checkout", tracePool, now))
		}
	}
	return out
}

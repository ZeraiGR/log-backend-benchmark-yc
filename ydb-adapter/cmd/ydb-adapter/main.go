// Command ydb-adapter accepts OTLP/HTTP log payloads on /v1/logs and
// persists them in YDB via BulkUpsert. It exists because the upstream
// OpenTelemetry Collector does not ship a YDB exporter, so the
// experiment uses otlphttp/<this-service> in the Collector pipeline.
package main

import (
	"compress/gzip"
	"context"
	"flag"
	"io"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"go.opentelemetry.io/collector/pdata/plog/plogotlp"

	"github.com/kagruzdev/hot-logs-bench/ydb-adapter/internal"
)

func main() {
	var (
		listen      = flag.String("listen", ":8080", "HTTP listen address")
		ydbEndpoint = flag.String("ydb", os.Getenv("YDB_ENDPOINT"), "YDB endpoint, e.g. grpcs://host:2135/?database=/ru-central1/db-id")
		tableName   = flag.String("table", "hot_logs", "YDB table name (relative to database root)")
		readTimeout = flag.Duration("read-timeout", 10*time.Second, "HTTP read timeout")
	)
	flag.Parse()

	if *ydbEndpoint == "" {
		log.Fatal("--ydb (or YDB_ENDPOINT env) is required")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	writer, err := internal.NewWriter(ctx, *ydbEndpoint, *tableName)
	if err != nil {
		log.Fatalf("ydb: %v", err)
	}
	defer func() {
		c, cf := context.WithTimeout(context.Background(), 5*time.Second)
		defer cf()
		_ = writer.Close(c)
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/v1/logs", makeOTLPHandler(writer))
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	srv := &http.Server{
		Addr:        *listen,
		Handler:     mux,
		ReadTimeout: *readTimeout,
	}

	go func() {
		log.Printf("ydb-adapter listening on %s, target=%s/%s", *listen, *ydbEndpoint, *tableName)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("listen: %v", err)
		}
	}()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	log.Println("shutdown signal received")

	shutdownCtx, sc := context.WithTimeout(context.Background(), 10*time.Second)
	defer sc()
	_ = srv.Shutdown(shutdownCtx)
}

func makeOTLPHandler(writer *internal.Writer) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		body, err := readBody(r)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		req := plogotlp.NewExportRequest()
		switch r.Header.Get("Content-Type") {
		case "application/x-protobuf", "":
			if err := req.UnmarshalProto(body); err != nil {
				http.Error(w, "decode protobuf: "+err.Error(), http.StatusBadRequest)
				return
			}
		case "application/json":
			if err := req.UnmarshalJSON(body); err != nil {
				http.Error(w, "decode json: "+err.Error(), http.StatusBadRequest)
				return
			}
		default:
			http.Error(w, "unsupported content type", http.StatusUnsupportedMediaType)
			return
		}
		records := internal.ConvertOTLP(req.Logs())
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		if err := writer.Write(ctx, records); err != nil {
			log.Printf("write: %v", err)
			http.Error(w, "write: "+err.Error(), http.StatusInternalServerError)
			return
		}
		// OTLP/HTTP success body is an empty ExportLogsServiceResponse;
		// here we return the same shape as the spec's partial-success.
		w.Header().Set("Content-Type", "application/x-protobuf")
		w.WriteHeader(http.StatusOK)
		resp := plogotlp.NewExportResponse()
		out, _ := resp.MarshalProto()
		_, _ = w.Write(out)
	}
}

func readBody(r *http.Request) ([]byte, error) {
	body := io.Reader(r.Body)
	if r.Header.Get("Content-Encoding") == "gzip" {
		gz, err := gzip.NewReader(r.Body)
		if err != nil {
			return nil, err
		}
		defer gz.Close()
		body = gz
	}
	return io.ReadAll(body)
}

// Command generator emits synthetic OTel log records according to a
// declarative YAML profile. It can drive a real backend through the
// OpenTelemetry Collector via OTLP/gRPC, materialise a JSONL dataset
// to disk, or run in no-op mode for self-benchmarking.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/kagruzdev/hot-logs-bench/generator/config"
	"github.com/kagruzdev/hot-logs-bench/generator/emit"
	"github.com/kagruzdev/hot-logs-bench/generator/gen"
)

func main() {
	var (
		profilePath = flag.String("profile", "", "path to YAML profile (overrides defaults)")
		mode        = flag.String("mode", "noop", "emitter mode: noop | file | otlp")
		output      = flag.String("output", "", "output file (mode=file). Use .gz for compression")
		endpoint    = flag.String("endpoint", "127.0.0.1:4317", "OTLP gRPC endpoint (mode=otlp)")
		insecureTLS = flag.Bool("insecure", true, "skip TLS for OTLP (true inside private VPC)")
		seed        = flag.Int64("seed", 0, "override profile seed (0 = use profile)")
		records    = flag.Int64("records", 0, "exact number of records to emit (0 = unbounded)")
		duration    = flag.Duration("duration", 0, "wall-clock duration to run (0 = unbounded)")
		startTime   = flag.String("start-time", "", "ISO8601 start timestamp; default = now()")
		workers     = flag.Int("workers", runtime.NumCPU(), "concurrent generator workers")
		printStats  = flag.Duration("stats-interval", 5*time.Second, "stats print interval (0 = off)")
	)
	flag.Parse()

	cfg, err := config.Load(*profilePath)
	if err != nil {
		log.Fatalf("load profile: %v", err)
	}
	if *seed != 0 {
		cfg.Seed = *seed
	}
	if err := config.Validate(cfg); err != nil {
		log.Fatalf("validate: %v", err)
	}

	// CLI --records overrides the profile's target_records; if neither
	// is set the run is bounded only by --duration or external signal.
	if *records == 0 && cfg.TargetRecords > 0 {
		*records = cfg.TargetRecords
	}

	// Resolve the timeline origin used by GenerateRecord and the burst schedule.
	origin := time.Now().UTC()
	if *startTime != "" {
		t, err := time.Parse(time.RFC3339Nano, *startTime)
		if err != nil {
			log.Fatalf("parse start-time: %v", err)
		}
		origin = t
	}

	rootCtx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Allow graceful shutdown on SIGINT/SIGTERM.
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		log.Println("signal received, shutting down…")
		cancel()
	}()

	emitter, err := buildEmitter(rootCtx, *mode, *output, *endpoint, *insecureTLS)
	if err != nil {
		log.Fatalf("build emitter: %v", err)
	}
	defer func() {
		ctx, c := context.WithTimeout(context.Background(), 30*time.Second)
		defer c()
		if err := emitter.Close(ctx); err != nil {
			log.Printf("emitter close: %v", err)
		}
	}()

	// One Generator per worker — each owns its own RNG seeded from the
	// configured seed plus the worker index, which keeps determinism
	// while letting goroutines run lock-free.
	totalRPS := cfg.Profile.SteadyRateRPS
	if totalRPS <= 0 {
		totalRPS = 50_000
	}
	perWorkerRPS := totalRPS / *workers
	if perWorkerRPS <= 0 {
		perWorkerRPS = 1
	}

	var (
		emitted int64
		errs    int64
		started = time.Now()
	)

	if *printStats > 0 {
		go statsLoop(rootCtx, &emitted, &errs, started, *printStats)
	}

	var wg sync.WaitGroup
	for w := 0; w < *workers; w++ {
		wg.Add(1)
		go func(workerID int) {
			defer wg.Done()
			workerCfg := *cfg
			// Worker 0 keeps the unmodified seed, so its CardinalityPool
			// matches the driver's IDPool (also seeded from cfg.Seed).
			// Workers >0 get a XOR'd seed to produce distinct sequences.
			workerCfg.Seed = cfg.Seed ^ int64(workerID)
			g := gen.New(&workerCfg, origin)
			runWorker(rootCtx, g, emitter, perWorkerRPS,
				perWorkerCount(*records, *workers, workerID),
				*duration, &emitted, &errs)
		}(w)
	}
	wg.Wait()

	// Final stats line.
	elapsed := time.Since(started)
	finalCount := atomic.LoadInt64(&emitted)
	rps := float64(finalCount) / elapsed.Seconds()
	fmt.Fprintf(os.Stderr, "done: emitted=%d elapsed=%s rps=%.0f errors=%d\n",
		finalCount, elapsed.Round(time.Millisecond), rps, atomic.LoadInt64(&errs))
}

func buildEmitter(ctx context.Context, mode, output, endpoint string, insecureTLS bool) (emit.Emitter, error) {
	switch mode {
	case "noop", "":
		return emit.NewNoopEmitter(), nil
	case "file":
		if output == "" {
			return nil, fmt.Errorf("--output is required for --mode=file")
		}
		return emit.NewFileEmitter(output)
	case "otlp":
		return emit.NewOTLPEmitter(ctx, emit.OTLPOptions{
			Endpoint:      endpoint,
			Insecure:      insecureTLS,
			BatchSize:     1000,
			FlushInterval: 100 * time.Millisecond,
		})
	}
	return nil, fmt.Errorf("unknown mode %q", mode)
}

// runWorker emits records at the requested rate. The timestamp the
// generator sees is the synthetic event time advancing in lockstep
// with wall time, so the burst schedule lines up with reality.
func runWorker(
	ctx context.Context,
	g *gen.Generator,
	em emit.Emitter,
	rps int,
	maxRecords int64,
	maxDuration time.Duration,
	emitted, errs *int64,
) {
	if rps <= 0 {
		return
	}
	tickInterval := time.Second / time.Duration(rps)
	if tickInterval < time.Microsecond {
		tickInterval = time.Microsecond
	}
	ticker := time.NewTicker(tickInterval)
	defer ticker.Stop()

	deadline := time.Time{}
	if maxDuration > 0 {
		deadline = time.Now().Add(maxDuration)
	}

	var local int64
	for {
		select {
		case <-ctx.Done():
			return
		case t := <-ticker.C:
			if !deadline.IsZero() && t.After(deadline) {
				return
			}
			rec := g.GenerateRecord(t)
			if err := em.Emit(ctx, rec); err != nil {
				atomic.AddInt64(errs, 1)
			} else {
				atomic.AddInt64(emitted, 1)
				local++
			}
			if maxRecords > 0 && local >= maxRecords {
				return
			}
		}
	}
}

func perWorkerCount(total int64, workers, idx int) int64 {
	if total <= 0 {
		return 0
	}
	per := total / int64(workers)
	if int64(idx) < total%int64(workers) {
		per++
	}
	return per
}

func statsLoop(ctx context.Context, emitted, errs *int64, started time.Time, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	var last int64
	var lastT = started
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			cur := atomic.LoadInt64(emitted)
			delta := cur - last
			rate := float64(delta) / now.Sub(lastT).Seconds()
			fmt.Fprintf(os.Stderr, "stats: emitted=%d delta=%d rps=%.0f errors=%d\n",
				cur, delta, rate, atomic.LoadInt64(errs))
			last = cur
			lastT = now
		}
	}
}

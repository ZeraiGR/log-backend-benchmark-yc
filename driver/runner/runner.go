// Package runner orchestrates benchmark phases: cold/hot runs, warmups,
// per-system rotation, OS page cache drops.
package runner

import (
	"context"
	"log"
	"math/rand"
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
	"github.com/kagruzdev/hot-logs-bench/driver/metrics"
	"github.com/kagruzdev/hot-logs-bench/driver/scenarios"
)

// Config controls the protocol parameters defined in §3.6.2–3.6.3.
type Config struct {
	WarmupRuns    int
	MeasureRuns   int
	PostDropPause time.Duration
	BetweenRuns   time.Duration
	Seed          int64
}

// DefaultConfig returns the protocol's default values.
func DefaultConfig() Config {
	return Config{
		WarmupRuns:    3,
		MeasureRuns:   30,
		PostDropPause: 2 * time.Second,
		BetweenRuns:   100 * time.Millisecond,
		Seed:          42,
	}
}

// BenchmarkRunner executes the experimental matrix.
type BenchmarkRunner struct {
	systems  []backends.LogBackend
	cfg      Config
	reporter *metrics.Reporter
	env      map[string]string
}

// NewRunner constructs a runner.
func NewRunner(systems []backends.LogBackend, cfg Config, r *metrics.Reporter, env map[string]string) *BenchmarkRunner {
	return &BenchmarkRunner{systems: systems, cfg: cfg, reporter: r, env: env}
}

// Run executes one scenario in either ColdRun or HotRun mode for one
// system. It applies the protocol exactly: cache drops + a single
// measurement for cold, warm-ups + N measurements for hot.
func (r *BenchmarkRunner) Run(
	ctx context.Context,
	system backends.LogBackend,
	scenario scenarios.QueryScenario,
	runType metrics.RunType,
) *metrics.ScenarioResult {
	res := &metrics.ScenarioResult{
		Timestamp: time.Now(),
		System:    system.Name(),
		Scenario:  scenario.Name(),
		RunType:   runType,
		Env:       r.env,
	}
	if runType == metrics.ColdRun {
		if err := dropOSPageCache(); err != nil {
			log.Printf("[%s] os page cache drop: %v (proceeding)", system.Name(), err)
		}
		if err := system.DropCache(ctx); err != nil {
			log.Printf("[%s] system cache drop: %v (proceeding)", system.Name(), err)
		}
		time.Sleep(r.cfg.PostDropPause)
		q := scenario.Query()
		out, err := system.Execute(ctx, q)
		if err != nil {
			res.Err = err.Error()
			return res
		}
		res.Measurements = []backends.QueryResult{out}
		return res
	}

	// Hot run: warmup + N measurements.
	for i := 0; i < r.cfg.WarmupRuns; i++ {
		if _, err := system.Execute(ctx, scenario.Query()); err != nil {
			log.Printf("[%s] warmup %d: %v", system.Name(), i, err)
		}
	}
	res.Measurements = make([]backends.QueryResult, 0, r.cfg.MeasureRuns)
	for i := 0; i < r.cfg.MeasureRuns; i++ {
		out, err := system.Execute(ctx, scenario.Query())
		if err != nil {
			log.Printf("[%s] measure %d: %v", system.Name(), i, err)
			continue
		}
		res.Measurements = append(res.Measurements, out)
		if r.cfg.BetweenRuns > 0 {
			time.Sleep(r.cfg.BetweenRuns)
		}
	}
	return res
}

// RunMatrix iterates every (factor, scenario, system, phase) tuple,
// rotating system order per factor to dilute warm-up artefacts.
func (r *BenchmarkRunner) RunMatrix(ctx context.Context, list []scenarios.QueryScenario) error {
	rng := rand.New(rand.NewSource(r.cfg.Seed))
	for _, sc := range list {
		factors := sc.Factors()
		if len(factors) == 0 {
			factors = []scenarios.FactorLevel{{Name: "default"}}
		}
		for _, f := range factors {
			sc.SetFactor(f)
			order := permutation(rng, len(r.systems))

			for _, idx := range order {
				sys := r.systems[idx]
				res := r.Run(ctx, sys, sc, metrics.ColdRun)
				res.Factor = f
				if err := r.reporter.Record(res); err != nil {
					log.Printf("reporter cold: %v", err)
				}
			}
			for _, idx := range order {
				sys := r.systems[idx]
				res := r.Run(ctx, sys, sc, metrics.HotRun)
				res.Factor = f
				if err := r.reporter.Record(res); err != nil {
					log.Printf("reporter hot: %v", err)
				}
			}
		}
	}
	return nil
}

func permutation(rng *rand.Rand, n int) []int {
	out := make([]int, n)
	for i := range out {
		out[i] = i
	}
	rng.Shuffle(n, func(i, j int) { out[i], out[j] = out[j], out[i] })
	return out
}

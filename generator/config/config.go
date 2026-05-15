package config

import "time"

// GeneratorConfig is the full parameterisation of one experimental run.
// Every statistical property of the produced log stream is controlled
// from this structure; nothing about the data is hard-coded.
type GeneratorConfig struct {
	Seed int64 `yaml:"seed"`

	TraceIDCardinality   int `yaml:"trace_id_cardinality"`
	RequestIDCardinality int `yaml:"request_id_cardinality"`
	SpanIDCardinality    int `yaml:"span_id_cardinality"`

	Services []ServiceConfig    `yaml:"services"`
	Hosts    []string           `yaml:"hosts"`
	Methods  []string           `yaml:"methods"`
	LevelWeights map[string]float64 `yaml:"level_weights"`

	BodySizeMeanBytes  int `yaml:"body_size_mean_bytes"`
	BodySizeSigmaBytes int `yaml:"body_size_sigma_bytes"`

	StacktraceFrequency float64 `yaml:"stacktrace_frequency"`
	StacktraceLinesMin  int     `yaml:"stacktrace_lines_min"`
	StacktraceLinesMax  int     `yaml:"stacktrace_lines_max"`

	// TargetRecords sets the F2 (volume) factor. The generator stops
	// after this many records have been emitted across all workers.
	// Zero = unbounded (driven by --duration / --records CLI flags).
	TargetRecords int64 `yaml:"target_records"`

	Profile ProfileConfig `yaml:"profile"`
}

// ProfileConfig describes the temporal load profile (steady state plus bursts).
type ProfileConfig struct {
	SteadyRateRPS            int                `yaml:"steady_rate_rps"`
	BurstMultiplier          float64            `yaml:"burst_multiplier"`
	BurstDuration            time.Duration      `yaml:"burst_duration"`
	BurstInterval            time.Duration      `yaml:"burst_interval"`
	BurstLevelWeights        map[string]float64 `yaml:"burst_level_weights"`
	BurstStacktraceFrequency float64            `yaml:"burst_stacktrace_frequency"`
}

// ServiceConfig describes one emulated micro-service.
type ServiceConfig struct {
	Name       string   `yaml:"name"`
	Version    string   `yaml:"version"`
	WeightFrac float64  `yaml:"weight"`
	Endpoints  []string `yaml:"endpoints"`
}

// Default returns sensible base values; profiles override only what they need.
func Default() GeneratorConfig {
	return GeneratorConfig{
		Seed:                 42,
		TraceIDCardinality:   100_000,
		RequestIDCardinality: 100_000,
		SpanIDCardinality:    1_000_000,
		Services: []ServiceConfig{
			{Name: "checkout", Version: "1.42.0", WeightFrac: 0.30, Endpoints: []string{"/cart", "/order", "/pay"}},
			{Name: "catalog", Version: "2.7.1", WeightFrac: 0.25, Endpoints: []string{"/items", "/search", "/promo"}},
			{Name: "auth", Version: "0.9.4", WeightFrac: 0.15, Endpoints: []string{"/login", "/logout", "/refresh"}},
			{Name: "delivery", Version: "3.1.0", WeightFrac: 0.15, Endpoints: []string{"/track", "/estimate"}},
			{Name: "search", Version: "1.0.7", WeightFrac: 0.10, Endpoints: []string{"/q", "/suggest"}},
			{Name: "billing", Version: "4.2.0", WeightFrac: 0.05, Endpoints: []string{"/invoice", "/refund"}},
		},
		Hosts:   []string{"node-a01", "node-a02", "node-a03", "node-a04", "node-a05"},
		Methods: []string{"GET", "POST", "PUT", "DELETE", "PATCH"},
		LevelWeights: map[string]float64{
			"INFO":  0.85,
			"WARN":  0.10,
			"ERROR": 0.04,
			"DEBUG": 0.01,
		},
		BodySizeMeanBytes:   200,
		BodySizeSigmaBytes:  80,
		StacktraceFrequency: 0.10,
		StacktraceLinesMin:  10,
		StacktraceLinesMax:  30,
		Profile: ProfileConfig{
			SteadyRateRPS:            50_000,
			BurstMultiplier:          5.0,
			BurstDuration:            5 * time.Minute,
			BurstInterval:            30 * time.Minute,
			BurstStacktraceFrequency: 0.80,
			BurstLevelWeights: map[string]float64{
				"INFO":  0.40,
				"WARN":  0.20,
				"ERROR": 0.39,
				"DEBUG": 0.01,
			},
		},
	}
}

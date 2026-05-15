package config

import (
	"fmt"
	"math"
	"os"

	"gopkg.in/yaml.v3"
)

// Load reads a YAML profile from disk and merges it onto the defaults.
// Missing fields keep their default values.
func Load(path string) (*GeneratorConfig, error) {
	cfg := Default()
	if path == "" {
		return &cfg, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read profile %s: %w", path, err)
	}
	if err := yaml.Unmarshal(data, &cfg); err != nil {
		return nil, fmt.Errorf("parse profile %s: %w", path, err)
	}
	if err := Validate(&cfg); err != nil {
		return nil, fmt.Errorf("validate profile %s: %w", path, err)
	}
	return &cfg, nil
}

// Validate checks invariants required by the generator: weights sum to 1,
// cardinalities positive, etc. Caught here rather than at run time.
func Validate(c *GeneratorConfig) error {
	if c.Seed == 0 {
		return fmt.Errorf("seed must be non-zero")
	}
	if c.TraceIDCardinality <= 0 || c.RequestIDCardinality <= 0 || c.SpanIDCardinality <= 0 {
		return fmt.Errorf("cardinalities must be positive")
	}
	if len(c.Services) == 0 {
		return fmt.Errorf("at least one service must be configured")
	}
	var svcSum float64
	for _, s := range c.Services {
		if s.WeightFrac <= 0 {
			return fmt.Errorf("service %q has non-positive weight", s.Name)
		}
		svcSum += s.WeightFrac
	}
	if math.Abs(svcSum-1.0) > 1e-6 {
		return fmt.Errorf("service weights sum to %.6f, expected 1.0", svcSum)
	}
	if err := validateLevelWeights(c.LevelWeights); err != nil {
		return fmt.Errorf("level_weights: %w", err)
	}
	if c.Profile.BurstLevelWeights != nil {
		if err := validateLevelWeights(c.Profile.BurstLevelWeights); err != nil {
			return fmt.Errorf("burst_level_weights: %w", err)
		}
	}
	if c.StacktraceFrequency < 0 || c.StacktraceFrequency > 1 {
		return fmt.Errorf("stacktrace_frequency must be in [0,1]")
	}
	if c.StacktraceLinesMin <= 0 || c.StacktraceLinesMax < c.StacktraceLinesMin {
		return fmt.Errorf("stacktrace lines bounds invalid")
	}
	if c.Profile.SteadyRateRPS <= 0 {
		return fmt.Errorf("steady_rate_rps must be positive")
	}
	return nil
}

func validateLevelWeights(w map[string]float64) error {
	if len(w) == 0 {
		return fmt.Errorf("empty")
	}
	var sum float64
	for _, v := range w {
		if v < 0 {
			return fmt.Errorf("negative weight")
		}
		sum += v
	}
	if math.Abs(sum-1.0) > 1e-6 {
		return fmt.Errorf("weights sum to %.6f, expected 1.0", sum)
	}
	return nil
}

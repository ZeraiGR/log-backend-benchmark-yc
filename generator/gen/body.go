package gen

import (
	"fmt"
	"math/rand"
	"strings"
)

// BodyGenerator produces a free-form log message of approximately
// log-normally distributed length. The phrase pool is chosen so the
// resulting text contains realistic tokens for full-text indices.
type BodyGenerator struct {
	rng       *rand.Rand
	mean      int
	sigma     int
	phrases   []string
	templates []string
}

// NewBodyGenerator builds a generator with the given target mean / sigma
// for body length in bytes.
func NewBodyGenerator(rng *rand.Rand, mean, sigma int) *BodyGenerator {
	return &BodyGenerator{
		rng:   rng,
		mean:  mean,
		sigma: sigma,
		phrases: []string{
			"request handled", "operation completed", "cache miss",
			"cache hit", "retry attempt", "downstream timeout",
			"validation failed", "user not found", "rate limit exceeded",
			"payment authorised", "stock decremented", "session expired",
			"token refreshed", "config reloaded", "shard rebalanced",
		},
		templates: []string{
			"%s for user_id=%d service_op=%s elapsed_ms=%d status=%d",
			"%s tenant=%d request_path=%s elapsed_ms=%d size=%d",
			"%s correlation=%d action=%s status=%d size=%d",
		},
	}
}

// Generate emits a message of approximately the configured length,
// tinted by the severity (errors include longer descriptions).
func (g *BodyGenerator) Generate(level string) string {
	target := LogNormalInt(g.rng, float64(g.mean), float64(g.sigma))
	if level == "ERROR" {
		target = int(float64(target) * 1.5)
	}
	if target < 32 {
		target = 32
	}
	tpl := g.templates[g.rng.Intn(len(g.templates))]
	phrase := g.phrases[g.rng.Intn(len(g.phrases))]
	base := fmt.Sprintf(tpl,
		phrase,
		g.rng.Int63n(1_000_000),
		g.phrases[g.rng.Intn(len(g.phrases))],
		g.rng.Intn(5000),
		200+g.rng.Intn(400),
	)
	if len(base) >= target {
		return base[:target]
	}
	// Pad with realistic-looking key=value tokens.
	var sb strings.Builder
	sb.Grow(target)
	sb.WriteString(base)
	for sb.Len() < target {
		fmt.Fprintf(&sb, " kv%d=%d",
			g.rng.Intn(50),
			g.rng.Int63n(1_000_000_000),
		)
	}
	out := sb.String()
	if len(out) > target {
		out = out[:target]
	}
	return out
}

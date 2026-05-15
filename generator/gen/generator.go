package gen

import (
	"encoding/hex"
	"math/rand"
	"sort"
	"time"

	"github.com/kagruzdev/hot-logs-bench/generator/config"
	"github.com/kagruzdev/hot-logs-bench/generator/model"
)

// Generator is the central object that produces LogRecord instances
// according to a GeneratorConfig. All randomness is derived from a
// single seeded *rand.Rand so the output is bit-for-bit reproducible.
type Generator struct {
	cfg            *config.GeneratorConfig
	rng            *rand.Rand
	traceIDs       *CardinalityPool
	requestIDs     *CardinalityPool
	spanIDs        *CardinalityPool
	burstSched     *BurstScheduler
	stackGen       *StacktraceGenerator
	bodyGen        *BodyGenerator
	steadyLevels   *WeightedSampler
	burstLevels    *WeightedSampler
	serviceCDF     []float64
	serviceList    []config.ServiceConfig
}

// SeedOffset* values are added to cfg.Seed before constructing each
// CardinalityPool. The driver's IDPool uses the same offsets so that
// driver Q1/Q4 queries hit IDs that the generator actually emitted.
// Numerical values must NEVER change without coordinating with
// driver/scenarios/pool.go.
const (
	SeedOffsetTrace   int64 = 1
	SeedOffsetRequest int64 = 2
	SeedOffsetSpan    int64 = 3
)

// New builds a Generator. `origin` is the timestamp from which the
// burst schedule is computed.
func New(cfg *config.GeneratorConfig, origin time.Time) *Generator {
	rng := rand.New(rand.NewSource(cfg.Seed))

	// Each ID pool gets its own RNG seeded from cfg.Seed + offset, so
	// the order of pool construction here doesn't shift downstream pool
	// content. The driver replicates this scheme to align IDs.
	traceIDs := NewCardinalityPool(cfg.TraceIDCardinality, "trace",
		rand.New(rand.NewSource(cfg.Seed+SeedOffsetTrace)))
	requestIDs := NewCardinalityPool(cfg.RequestIDCardinality, "req",
		rand.New(rand.NewSource(cfg.Seed+SeedOffsetRequest)))
	spanIDs := NewCardinalityPool(cfg.SpanIDCardinality, "span",
		rand.New(rand.NewSource(cfg.Seed+SeedOffsetSpan)))

	steady := NewWeightedSampler(cfg.LevelWeights, rng)
	var burst *WeightedSampler
	if len(cfg.Profile.BurstLevelWeights) > 0 {
		burst = NewWeightedSampler(cfg.Profile.BurstLevelWeights, rng)
	} else {
		burst = steady
	}

	// Service CDF for sampling.
	services := make([]config.ServiceConfig, len(cfg.Services))
	copy(services, cfg.Services)
	sort.Slice(services, func(i, j int) bool { return services[i].Name < services[j].Name })
	cdf := make([]float64, len(services))
	var acc float64
	for i, s := range services {
		acc += s.WeightFrac
		cdf[i] = acc
	}

	return &Generator{
		cfg:          cfg,
		rng:          rng,
		traceIDs:     traceIDs,
		requestIDs:   requestIDs,
		spanIDs:      spanIDs,
		burstSched:   NewBurstScheduler(origin, cfg.Profile.BurstDuration, cfg.Profile.BurstInterval),
		stackGen:     NewStacktraceGenerator(rng),
		bodyGen:      NewBodyGenerator(rng, cfg.BodySizeMeanBytes, cfg.BodySizeSigmaBytes),
		steadyLevels: steady,
		burstLevels:  burst,
		serviceCDF:   cdf,
		serviceList:  services,
	}
}

// TraceIDs / RequestIDs expose the underlying pools so the driver can
// pick known-good IDs for query verification.
func (g *Generator) TraceIDs() *CardinalityPool   { return g.traceIDs }
func (g *Generator) RequestIDs() *CardinalityPool { return g.requestIDs }

// Services returns the ordered service list (matches sample distribution).
func (g *Generator) Services() []config.ServiceConfig { return g.serviceList }

// IsInBurst exposes the schedule for callers that want to instrument
// the burst phase separately.
func (g *Generator) IsInBurst(t time.Time) bool { return g.burstSched.IsInBurst(t) }

// GenerateRecord produces one record at the supplied timestamp.
// The caller owns the returned record; release it via model.ReleaseRecord
// once the emitter has serialised it.
func (g *Generator) GenerateRecord(ts time.Time) *model.LogRecord {
	rec := model.AcquireRecord()
	inBurst := g.burstSched.IsInBurst(ts)

	svc := g.sampleService()
	level := g.sampleLevel(inBurst)

	rec.Timestamp = ts
	rec.SeverityText = level
	rec.SeverityNumber = severityNumber(level)
	rec.ServiceName = svc.Name
	rec.ServiceVersion = svc.Version
	rec.HostName = g.sampleHost()
	rec.TraceID = g.traceIDs.Next()
	rec.SpanID = g.generateSpanIDHex()
	rec.RequestID = g.requestIDs.Next()
	rec.HTTPMethod = g.sampleMethod()
	rec.HTTPStatusCode = g.sampleStatus(level)
	rec.Body = g.bodyGen.Generate(level)

	stackProb := g.cfg.StacktraceFrequency
	if inBurst && g.cfg.Profile.BurstStacktraceFrequency > 0 {
		stackProb = g.cfg.Profile.BurstStacktraceFrequency
	}
	if isError(level) && g.rng.Float64() < stackProb {
		rec.Stacktrace = g.stackGen.Generate(
			g.cfg.StacktraceLinesMin,
			g.cfg.StacktraceLinesMax,
			svc.Name,
		)
	}
	return rec
}

func (g *Generator) sampleService() config.ServiceConfig {
	u := g.rng.Float64()
	idx := sort.SearchFloat64s(g.serviceCDF, u)
	if idx >= len(g.serviceList) {
		idx = len(g.serviceList) - 1
	}
	return g.serviceList[idx]
}

func (g *Generator) sampleLevel(inBurst bool) string {
	if inBurst {
		return g.burstLevels.Sample()
	}
	return g.steadyLevels.Sample()
}

func (g *Generator) sampleHost() string {
	if len(g.cfg.Hosts) == 0 {
		return "unknown"
	}
	return g.cfg.Hosts[g.rng.Intn(len(g.cfg.Hosts))]
}

func (g *Generator) sampleMethod() string {
	if len(g.cfg.Methods) == 0 {
		return "GET"
	}
	return g.cfg.Methods[g.rng.Intn(len(g.cfg.Methods))]
}

func (g *Generator) sampleStatus(level string) uint16 {
	switch level {
	case "ERROR":
		// 50x mostly, with occasional 4xx.
		if g.rng.Float64() < 0.7 {
			return uint16(500 + g.rng.Intn(4))
		}
		return uint16(400 + g.rng.Intn(50))
	case "WARN":
		if g.rng.Float64() < 0.5 {
			return uint16(400 + g.rng.Intn(50))
		}
		return uint16(200 + g.rng.Intn(2))
	default:
		return uint16(200 + g.rng.Intn(2))
	}
}

func (g *Generator) generateSpanIDHex() string {
	var b [8]byte
	for i := range b {
		b[i] = byte(g.rng.Intn(256))
	}
	return hex.EncodeToString(b[:])
}

func severityNumber(level string) uint8 {
	// Aligned with OpenTelemetry severity number ranges.
	switch level {
	case "TRACE":
		return 1
	case "DEBUG":
		return 5
	case "INFO":
		return 9
	case "WARN":
		return 13
	case "ERROR":
		return 17
	case "FATAL":
		return 21
	}
	return 0
}

func isError(level string) bool {
	return level == "ERROR" || level == "FATAL"
}

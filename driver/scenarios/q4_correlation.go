package scenarios

import (
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
)

// Q4Correlation is a trace_id-based correlation: all log lines that
// share the same trace, across services. The IDField stays fixed at
// "trace_id" but the IDValue rotates from an external pool so the
// driver visits hot, warm and cold values evenly.
type Q4Correlation struct {
	Service    string
	IDPool     *IDPool
	WindowSize time.Duration
	Reference  time.Time
	Limit      int
	factor     FactorLevel
	factorList []FactorLevel
}

func NewQ4Correlation(service string, pool *IDPool, ref time.Time) *Q4Correlation {
	return &Q4Correlation{
		Service:    service,
		IDPool:     pool,
		WindowSize: 24 * time.Hour,
		Reference:  ref,
		Limit:      500,
	}
}

func (s *Q4Correlation) Name() string                 { return "Q4" }
func (s *Q4Correlation) Pattern() backends.QueryPattern { return backends.Q4 }

func (s *Q4Correlation) Query() backends.Query {
	return backends.Query{
		Pattern:  backends.Q4,
		TimeFrom: s.Reference.Add(-s.WindowSize),
		TimeTo:   s.Reference,
		Service:  s.Service,
		IDField:  "trace_id",
		IDValue:  s.IDPool.Next(),
		Limit:    s.Limit,
	}
}

func (s *Q4Correlation) VerificationQuery() backends.Query {
	return backends.Query{
		Pattern:  backends.Q4,
		TimeFrom: s.Reference.Add(-s.WindowSize),
		TimeTo:   s.Reference,
		Service:  s.Service,
		IDField:  "trace_id",
		IDValue:  s.IDPool.At(0),
		Limit:    s.Limit,
	}
}

func (s *Q4Correlation) Factors() []FactorLevel { return s.factorList }
func (s *Q4Correlation) SetFactor(f FactorLevel) { s.factor = f }

func (s *Q4Correlation) WithFactors(fs []FactorLevel) *Q4Correlation {
	s.factorList = fs
	return s
}

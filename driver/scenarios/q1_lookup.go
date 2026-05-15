package scenarios

import (
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
)

// Q1Lookup is the "needle in a haystack" pattern: an exact match on
// a high-cardinality identifier (request_id) plus a service filter.
type Q1Lookup struct {
	Service     string
	IDPool      *IDPool
	IDField     string
	WindowSize  time.Duration
	Reference   time.Time
	Limit       int
	factor      FactorLevel
	factorIdx   int
	factorList  []FactorLevel
}

// NewQ1Lookup constructs the scenario with sensible defaults for
// window/limit. `pool` provides the ID values to query for.
func NewQ1Lookup(service, idField string, pool *IDPool, ref time.Time) *Q1Lookup {
	return &Q1Lookup{
		Service:    service,
		IDField:    idField,
		IDPool:     pool,
		WindowSize: 24 * time.Hour,
		Reference:  ref,
		Limit:      100,
	}
}

func (s *Q1Lookup) Name() string                 { return "Q1" }
func (s *Q1Lookup) Pattern() backends.QueryPattern { return backends.Q1 }

// Query rotates through the ID pool for each call.
func (s *Q1Lookup) Query() backends.Query {
	return backends.Query{
		Pattern:  backends.Q1,
		TimeFrom: s.Reference.Add(-s.WindowSize),
		TimeTo:   s.Reference,
		Service:  s.Service,
		IDField:  s.IDField,
		IDValue:  s.IDPool.Next(),
		Limit:    s.Limit,
	}
}

// VerificationQuery picks a fixed ID (index 0) so the same query is
// reproducible across systems for sanity checks.
func (s *Q1Lookup) VerificationQuery() backends.Query {
	return backends.Query{
		Pattern:  backends.Q1,
		TimeFrom: s.Reference.Add(-s.WindowSize),
		TimeTo:   s.Reference,
		Service:  s.Service,
		IDField:  s.IDField,
		IDValue:  s.IDPool.At(0),
		Limit:    s.Limit,
	}
}

func (s *Q1Lookup) Factors() []FactorLevel { return s.factorList }
func (s *Q1Lookup) SetFactor(f FactorLevel) { s.factor = f }

// WithFactors lets the runner attach factor levels (cardinality,
// volume, stack frequency, stack lines) before iteration begins.
func (s *Q1Lookup) WithFactors(fs []FactorLevel) *Q1Lookup {
	s.factorList = fs
	return s
}

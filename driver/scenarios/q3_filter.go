package scenarios

import (
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
)

// Q3Filter is a structured filter over severity_text + service_name
// across the whole hot window. Tests range scans, not pinpoint lookups.
type Q3Filter struct {
	Service    string
	WindowSize time.Duration
	Reference  time.Time
	Limit      int
	factor     FactorLevel
	factorList []FactorLevel
}

func NewQ3Filter(service string, ref time.Time) *Q3Filter {
	return &Q3Filter{
		Service:    service,
		WindowSize: 24 * time.Hour,
		Reference:  ref,
		Limit:      1000,
	}
}

func (s *Q3Filter) Name() string                 { return "Q3" }
func (s *Q3Filter) Pattern() backends.QueryPattern { return backends.Q3 }

func (s *Q3Filter) Query() backends.Query {
	return backends.Query{
		Pattern:  backends.Q3,
		TimeFrom: s.Reference.Add(-s.WindowSize),
		TimeTo:   s.Reference,
		Service:  s.Service,
		Limit:    s.Limit,
	}
}

func (s *Q3Filter) VerificationQuery() backends.Query {
	return s.Query()
}

func (s *Q3Filter) Factors() []FactorLevel { return s.factorList }
func (s *Q3Filter) SetFactor(f FactorLevel) { s.factor = f }

func (s *Q3Filter) WithFactors(fs []FactorLevel) *Q3Filter {
	s.factorList = fs
	return s
}

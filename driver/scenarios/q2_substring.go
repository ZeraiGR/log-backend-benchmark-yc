package scenarios

import (
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
)

// Q2Substring searches for an exception keyword inside the stacktrace
// field. Substrings rotate from a fixed list to spread cache effects.
type Q2Substring struct {
	Service    string
	Substrings []string
	cursor     int
	WindowSize time.Duration
	Reference  time.Time
	Limit      int
	factor     FactorLevel
	factorList []FactorLevel
}

// NewQ2Substring builds the scenario with the canonical exception
// list from the generator. Keywords match real Go runtime traces.
func NewQ2Substring(service string, ref time.Time) *Q2Substring {
	return &Q2Substring{
		Service: service,
		Substrings: []string{
			"NullPointerException",
			"IndexOutOfBoundsException",
			"IllegalStateException",
			"context deadline exceeded",
			"connection refused",
		},
		WindowSize: 24 * time.Hour,
		Reference:  ref,
		Limit:      500,
	}
}

func (s *Q2Substring) Name() string                 { return "Q2" }
func (s *Q2Substring) Pattern() backends.QueryPattern { return backends.Q2 }

func (s *Q2Substring) nextSubstring() string {
	v := s.Substrings[s.cursor%len(s.Substrings)]
	s.cursor++
	return v
}

func (s *Q2Substring) Query() backends.Query {
	return backends.Query{
		Pattern:   backends.Q2,
		TimeFrom:  s.Reference.Add(-s.WindowSize),
		TimeTo:    s.Reference,
		Service:   s.Service,
		Substring: s.nextSubstring(),
		Limit:     s.Limit,
	}
}

func (s *Q2Substring) VerificationQuery() backends.Query {
	return backends.Query{
		Pattern:   backends.Q2,
		TimeFrom:  s.Reference.Add(-s.WindowSize),
		TimeTo:    s.Reference,
		Service:   s.Service,
		Substring: s.Substrings[0],
		Limit:     s.Limit,
	}
}

func (s *Q2Substring) Factors() []FactorLevel { return s.factorList }
func (s *Q2Substring) SetFactor(f FactorLevel) { s.factor = f }

func (s *Q2Substring) WithFactors(fs []FactorLevel) *Q2Substring {
	s.factorList = fs
	return s
}

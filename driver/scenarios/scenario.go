// Package scenarios maps the abstract query patterns Q1–Q4 onto
// concrete parameterised queries that the runner can hand to a
// backend. A scenario is "stateful" only insofar as it keeps the
// last picked ID/substring; the pick itself is deterministic, derived
// from the dataset seed.
package scenarios

import (
	"github.com/kagruzdev/hot-logs-bench/driver/backends"
)

// QueryScenario produces backends.Query instances of one pattern.
// The same scenario is invoked against every system to keep the
// workload identical.
type QueryScenario interface {
	Name() string
	Pattern() backends.QueryPattern

	// Query returns the next query to execute. Implementations rotate
	// through their parameter pool deterministically.
	Query() backends.Query

	// VerificationQuery returns a query that should yield the same
	// row count on every system, used by verify.Equivalence.
	VerificationQuery() backends.Query

	// Factors lists the factor levels this scenario will iterate over;
	// the runner sets one of them via SetFactor before each phase.
	Factors() []FactorLevel
	SetFactor(FactorLevel)
}

// FactorLevel is one configuration row in the experiment design matrix.
type FactorLevel struct {
	Name        string
	Cardinality int
	VolumeGB    int
	StackFreq   float64
	StackLines  int
}

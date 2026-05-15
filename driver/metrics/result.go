// Package metrics records benchmark measurements to disk.
package metrics

import (
	"time"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
	"github.com/kagruzdev/hot-logs-bench/driver/scenarios"
)

// RunType discriminates cold from hot runs.
type RunType string

const (
	ColdRun RunType = "cold"
	HotRun  RunType = "hot"
)

// ScenarioResult is the raw output of one scenario × system × phase
// combination. Reporter serialises one JSONL line per Measurement.
type ScenarioResult struct {
	Timestamp    time.Time
	System       string
	Scenario     string
	RunType      RunType
	Factor       scenarios.FactorLevel
	Measurements []backends.QueryResult
	Query        string
	Env          map[string]string
	Err          string
}

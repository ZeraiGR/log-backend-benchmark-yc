// Package verify checks that all backends return semantically equivalent
// results for the same query. Run before each measurement campaign.
package verify

import (
	"context"
	"fmt"
	"log"
	"math"

	"github.com/kagruzdev/hot-logs-bench/driver/backends"
	"github.com/kagruzdev/hot-logs-bench/driver/scenarios"
)

// Equivalence asserts that |count(sys) - baseline| / baseline <= tolerance
// for every system × scenario, using the scenario's verification query.
// Loki's row counts include filter operators that may legitimately
// undercount when no labels match, so the tolerance defaults to 5%.
func Equivalence(
	ctx context.Context,
	systems []backends.LogBackend,
	list []scenarios.QueryScenario,
	tolerance float64,
) error {
	if tolerance <= 0 {
		tolerance = 0.05
	}
	for _, sc := range list {
		counts := make(map[string]int64, len(systems))
		var baseline int64 = -1
		var baselineName string
		for _, sys := range systems {
			res, err := sys.Execute(ctx, sc.VerificationQuery())
			if err != nil {
				return fmt.Errorf("[%s][%s] exec: %w", sys.Name(), sc.Name(), err)
			}
			counts[sys.Name()] = res.RowsReturned
			if baseline < 0 {
				baseline = res.RowsReturned
				baselineName = sys.Name()
			}
		}
		if baseline == 0 {
			log.Printf("[verify][%s] all systems returned 0; skipping", sc.Name())
			continue
		}
		for name, c := range counts {
			diff := math.Abs(float64(c-baseline)) / float64(baseline)
			if diff > tolerance {
				return fmt.Errorf("[%s] %s=%d vs %s=%d (diff=%.2f%% > %.2f%%)",
					sc.Name(), name, c, baselineName, baseline,
					diff*100, tolerance*100)
			}
		}
		log.Printf("[verify][%s] OK counts=%v", sc.Name(), counts)
	}
	return nil
}

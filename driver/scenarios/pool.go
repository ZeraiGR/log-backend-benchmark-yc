package scenarios

import (
	"fmt"
	"math/rand"
)

// SeedOffset* values mirror generator/gen/generator.go. The driver's
// IDPool seeds for trace/request/span use the same offsets so the
// resulting pools are bit-for-bit identical to the generator's
// CardinalityPools — a precondition for Q1/Q4 to hit real rows.
const (
	SeedOffsetTrace   int64 = 1
	SeedOffsetRequest int64 = 2
	SeedOffsetSpan    int64 = 3
)

// IDPool is a deterministic pool of identifier values used by Q1/Q4.
// The same dataset seed reproduces the same pool, which means the
// driver and the generator agree on which IDs actually exist in the
// hot dataset and which are purposefully absent.
type IDPool struct {
	values []string
	cursor int
}

// NewIDPool builds a pool of `size` IDs of the form
// "<prefix>-<32 hex chars>". Cursor starts at 0; Next() advances it
// in round-robin order so a long benchmark run touches every value.
func NewIDPool(size int, prefix string, seed int64) *IDPool {
	rng := rand.New(rand.NewSource(seed))
	vals := make([]string, size)
	for i := 0; i < size; i++ {
		vals[i] = fmt.Sprintf("%s-%016x%016x", prefix, rng.Int63(), rng.Int63())
	}
	return &IDPool{values: vals}
}

// Next returns the next ID in round-robin order.
func (p *IDPool) Next() string {
	v := p.values[p.cursor%len(p.values)]
	p.cursor++
	return v
}

// At returns the value at the given absolute index.
func (p *IDPool) At(i int) string { return p.values[i%len(p.values)] }

// Size returns the configured cardinality.
func (p *IDPool) Size() int { return len(p.values) }

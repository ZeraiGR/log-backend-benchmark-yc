package gen

import (
	"fmt"
	"math/rand"
)

// CardinalityPool manages a fixed-size pool of unique identifiers.
// Once the pool is built (deterministically from the seeded RNG)
// every Next() call samples uniformly with replacement, which gives
// the desired empirical cardinality regardless of the number of
// generated records.
type CardinalityPool struct {
	pool []string
	rng  *rand.Rand
	size int
}

// NewCardinalityPool builds a pool of `cardinality` unique IDs of the
// form "<prefix>-<32 hex chars>". Pool memory is O(cardinality * 50 B);
// 1M entries ≈ 50 MB, which is acceptable for the largest factor level.
func NewCardinalityPool(cardinality int, prefix string, rng *rand.Rand) *CardinalityPool {
	if cardinality <= 0 {
		panic("cardinality must be positive")
	}
	pool := make([]string, cardinality)
	for i := 0; i < cardinality; i++ {
		pool[i] = fmt.Sprintf("%s-%016x%016x", prefix, rng.Int63(), rng.Int63())
	}
	return &CardinalityPool{pool: pool, rng: rng, size: cardinality}
}

// Next returns a uniformly-sampled ID from the pool.
func (p *CardinalityPool) Next() string {
	return p.pool[p.rng.Intn(p.size)]
}

// At returns the ID at a specific index. Used by the driver to pick
// "known-good" IDs for query verification (must match what the
// generator produced for the same seed).
func (p *CardinalityPool) At(i int) string {
	return p.pool[i%p.size]
}

// Size reports the configured cardinality.
func (p *CardinalityPool) Size() int { return p.size }

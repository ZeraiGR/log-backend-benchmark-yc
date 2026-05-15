package gen

import (
	"math"
	"math/rand"
	"sort"
)

// WeightedSampler samples a string key proportional to its weight.
// Internally pre-computes a CDF for O(log n) sampling.
type WeightedSampler struct {
	keys []string
	cdf  []float64
	rng  *rand.Rand
}

// NewWeightedSampler builds a sampler over the given map. Weights need
// not be normalised; the constructor normalises them.
func NewWeightedSampler(weights map[string]float64, rng *rand.Rand) *WeightedSampler {
	keys := make([]string, 0, len(weights))
	for k := range weights {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	var sum float64
	for _, k := range keys {
		sum += weights[k]
	}
	cdf := make([]float64, len(keys))
	var acc float64
	for i, k := range keys {
		acc += weights[k] / sum
		cdf[i] = acc
	}
	return &WeightedSampler{keys: keys, cdf: cdf, rng: rng}
}

// Sample returns one key drawn from the configured distribution.
func (s *WeightedSampler) Sample() string {
	u := s.rng.Float64()
	idx := sort.SearchFloat64s(s.cdf, u)
	if idx >= len(s.keys) {
		idx = len(s.keys) - 1
	}
	return s.keys[idx]
}

// LogNormalInt returns a positive integer drawn from a log-normal
// distribution with the given arithmetic mean and stddev. Used for
// body-size sampling (heavy tail, no negative values).
func LogNormalInt(rng *rand.Rand, mean, sigma float64) int {
	if mean <= 0 {
		return 0
	}
	// Convert (mean, sigma) of the underlying normal distribution from
	// arithmetic mean/std using moment-matching.
	variance := sigma * sigma
	mu := math.Log(mean*mean / math.Sqrt(variance+mean*mean))
	sd := math.Sqrt(math.Log(1 + variance/(mean*mean)))
	v := math.Exp(rng.NormFloat64()*sd + mu)
	if v < 1 {
		return 1
	}
	if v > 1e7 {
		return 1e7
	}
	return int(v)
}

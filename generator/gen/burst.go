package gen

import "time"

// BurstScheduler decides whether a given timestamp falls inside an
// "incident" burst window. The pattern is deterministic: from the
// reference origin, a burst of length BurstDuration starts every
// BurstInterval. The schedule is independent of wall clock so that
// different runs aligned by their start time observe the same shape.
type BurstScheduler struct {
	origin   time.Time
	burst    time.Duration
	interval time.Duration
}

// NewBurstScheduler builds a scheduler. burst <= 0 disables bursts.
func NewBurstScheduler(origin time.Time, burst, interval time.Duration) *BurstScheduler {
	return &BurstScheduler{origin: origin, burst: burst, interval: interval}
}

// IsInBurst reports whether `t` is currently inside a burst window.
// Disabled (burst <= 0) returns false unconditionally.
func (b *BurstScheduler) IsInBurst(t time.Time) bool {
	if b.burst <= 0 || b.interval <= 0 {
		return false
	}
	delta := t.Sub(b.origin)
	if delta < 0 {
		return false
	}
	phase := delta % b.interval
	return phase < b.burst
}

// Multiplier returns the rate multiplier that the rate-limiter should
// apply at time `t`. Outside a burst the multiplier is 1.0.
func (b *BurstScheduler) Multiplier(t time.Time, burstMul float64) float64 {
	if b.IsInBurst(t) {
		return burstMul
	}
	return 1.0
}

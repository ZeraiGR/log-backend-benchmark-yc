package gen

import (
	"fmt"
	"math/rand"
	"strings"
)

// stacktracePackages and stacktraceFunctions deliberately resemble the
// shape of real Go runtime traces so that downstream tokenisation
// (ClickHouse tokenbf_v1, OpenSearch standard analyzer) sees a
// realistic alphabet rather than uniform random strings.
var stacktracePackages = []string{
	"http", "grpc", "kafka", "redis", "postgres", "mongo",
	"otel", "logger", "metrics", "tracer", "auth", "billing",
	"cart", "order", "delivery", "search", "catalog", "promo",
	"middleware", "handler", "service", "repository", "transport",
}

var stacktraceFunctions = []string{
	"ServeHTTP", "Handle", "Process", "Run", "Execute", "Dispatch",
	"Encode", "Decode", "Marshal", "Unmarshal", "Validate", "Authorize",
	"Authenticate", "Lookup", "Insert", "Update", "Delete", "Commit",
	"Rollback", "Connect", "Close", "Flush", "Sync", "Wait",
	"NewClient", "NewServer", "Listen", "Accept", "Read", "Write",
}

var stacktraceExceptions = []string{
	"NullPointerException",
	"IndexOutOfBoundsException",
	"IllegalStateException",
	"runtime error: invalid memory address",
	"context deadline exceeded",
	"connection refused",
	"i/o timeout",
}

// StacktraceGenerator emits Go-runtime-style stack traces with a
// configurable number of frames.
type StacktraceGenerator struct {
	rng *rand.Rand
}

// NewStacktraceGenerator returns a generator backed by the supplied RNG.
func NewStacktraceGenerator(rng *rand.Rand) *StacktraceGenerator {
	return &StacktraceGenerator{rng: rng}
}

// Generate produces one stack trace whose depth lies uniformly in
// [minLines, maxLines]. The first line is an exception summary with
// the originating service in scope.
func (g *StacktraceGenerator) Generate(minLines, maxLines int, svcName string) string {
	n := minLines
	if maxLines > minLines {
		n = minLines + g.rng.Intn(maxLines-minLines+1)
	}
	exception := stacktraceExceptions[g.rng.Intn(len(stacktraceExceptions))]
	var sb strings.Builder
	sb.Grow(120 * n)
	fmt.Fprintf(&sb, "panic: %s in %s\n", exception, svcName)
	sb.WriteString("goroutine 1 [running]:\n")
	for i := 0; i < n; i++ {
		pkg := stacktracePackages[g.rng.Intn(len(stacktracePackages))]
		fn := stacktraceFunctions[g.rng.Intn(len(stacktraceFunctions))]
		line := 10 + g.rng.Intn(500)
		offset := g.rng.Intn(0x200) + 0x10
		fmt.Fprintf(&sb, "%s/%s.%s(...)\n", svcName, pkg, fn)
		fmt.Fprintf(&sb, "\t/home/app/%s/%s.go:%d +0x%x\n", pkg, pkg, line, offset)
	}
	return sb.String()
}

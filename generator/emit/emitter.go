package emit

import (
	"context"

	"github.com/kagruzdev/hot-logs-bench/generator/model"
)

// Emitter is the boundary between the generator and the transport.
// Emit must be safe for concurrent use; implementations buffer
// internally and flush periodically.
type Emitter interface {
	Emit(ctx context.Context, rec *model.LogRecord) error
	Flush(ctx context.Context) error
	Close(ctx context.Context) error
}

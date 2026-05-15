// Package internal hosts helpers shared between the HTTP entrypoint
// and the YDB writer. Kept under internal/ to discourage downstream
// reuse since the schema is specific to this experiment.
package internal

import (
	"hash/fnv"
	"time"
)

// ShardID computes the shard prefix for a record. The same function
// must be used by every producer that writes to the table or the
// primary key distribution will become uneven.
func ShardID(serviceName string) uint8 {
	h := fnv.New32a()
	_, _ = h.Write([]byte(serviceName))
	return uint8(h.Sum32() % 64)
}

// BucketTS computes the hour bucket id used as the second component
// of the YDB primary key.
func BucketTS(t time.Time) uint32 {
	return uint32(t.Unix() / 3600)
}

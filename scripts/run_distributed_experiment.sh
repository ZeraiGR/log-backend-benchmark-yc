#!/usr/bin/env bash
# Run on bench-driver. End-to-end orchestration:
#   1. SSH bench-load-gen, start generator pushing OTLP to bench-otelcol
#      for INGEST_DURATION (defaults to 5m).
#   2. Wait briefly for ingest to settle.
#   3. Run the local driver against the configured backends.
#   4. Tar and upload results to s3://bench-datasets/results/<run-id>.tgz.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSH_KEY="$HOME/.ssh/bench"
# Peers may be recreated between runs; skip strict host-key checking.
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i $SSH_KEY"
RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"

INGEST_DURATION="${INGEST_DURATION:-5m}"
PROFILE="${PROFILE:-profiles/base.yaml}"
SETTLE="${SETTLE:-30s}"

: "${SYSTEMS:=clickhouse-base,opensearch,ydb}"
: "${SCENARIOS:=Q1,Q2,Q3,Q4}"
WARMUP="${WARMUP:-3}"
MEASURE="${MEASURE:-30}"

set -a
# shellcheck disable=SC1090
source "$ROOT/.env.bench"
set +a

# Peer addresses. provision.sh injects internal IPs via env, bypassing
# Yandex Cloud DNS (which publishes the Linux hostname `load-gen`, not
# the resource name `bench-load-gen`). Fall back to Linux hostnames if
# the env is unset — older invocations that called this script directly.
LOAD_GEN_HOST="${LOAD_GEN_HOST:-load-gen}"
OTELCOL_HOST="${OTELCOL_HOST:-otelcol}"

# Sanity probe — if the resolved address doesn't accept SSH, fail loudly
# instead of letting `nohup ... &` hide the error inside the remote shell.
if ! ssh $SSH_OPTS -o BatchMode=yes -o ConnectTimeout=5 \
        "ubuntu@$LOAD_GEN_HOST" "true" 2>/tmp/ssh-loadgen.err; then
    echo "ERROR: ssh to ubuntu@$LOAD_GEN_HOST failed:" >&2
    cat /tmp/ssh-loadgen.err >&2
    echo "Hint: pass LOAD_GEN_HOST=<internal-ip> when calling this script." >&2
    exit 1
fi

mkdir -p "$ROOT/results"
OUT="$ROOT/results/${RUN_ID}.jsonl"
echo "==> run-id   : $RUN_ID"
echo "==> profile  : $PROFILE"
echo "==> ingest   : $INGEST_DURATION on $LOAD_GEN_HOST -> $OTELCOL_HOST:4317"
echo "==> systems  : $SYSTEMS"
echo "==> scenarios: $SCENARIOS"
echo "==> output   : $OUT"

echo "==> kicking off generator on $LOAD_GEN_HOST"
# Launch in nohup-background on the remote, but capture the PID locally
# so the next step can verify the process is really running.
GEN_PID=$(ssh $SSH_OPTS "ubuntu@$LOAD_GEN_HOST" "bash -lc '
    cd /opt/bench
    nohup ./generator --profile profiles/$(basename "$PROFILE") \
        --mode otlp --endpoint $OTELCOL_HOST:4317 --insecure \
        --duration $INGEST_DURATION --workers 4 --stats-interval 30s \
        > /tmp/generator.log 2>&1 &
    echo \$!
'")
[[ -n "$GEN_PID" && "$GEN_PID" =~ ^[0-9]+$ ]] \
    || { echo "ERROR: failed to start generator (got pid=\"$GEN_PID\")" >&2; exit 1; }
echo "    generator pid: $GEN_PID on $LOAD_GEN_HOST"

# Ensure the generator process is gone at script exit, even on
# failure or Ctrl-C. Avoids "Text file busy" on the next deploy.
cleanup_generator() {
    # See deploy_peers.sh: `pkill -x generator` matches by executable
    # basename (comm), so it doesn't self-match the parent shell. `-f`
    # would kill its own ssh session.
    ssh $SSH_OPTS "ubuntu@$LOAD_GEN_HOST" "kill $GEN_PID 2>/dev/null; sleep 1; pkill -x generator 2>/dev/null; true" >/dev/null 2>&1 || true
}
trap cleanup_generator EXIT

# Confirm it didn't immediately exit.
sleep 2
if ! ssh $SSH_OPTS "ubuntu@$LOAD_GEN_HOST" "kill -0 $GEN_PID 2>/dev/null"; then
    echo "ERROR: generator pid $GEN_PID died within 2s. Tail of /tmp/generator.log:" >&2
    ssh $SSH_OPTS "ubuntu@$LOAD_GEN_HOST" "tail -30 /tmp/generator.log" >&2 || true
    exit 1
fi

echo "==> waiting $INGEST_DURATION for ingest"
DURATION_SEC=$(python3 -c "
import re,sys
v=sys.argv[1]; m=re.match(r'^(\d+)([smh])$',v); n,u=m.group(1),m.group(2)
print(int(n)*{'s':1,'m':60,'h':3600}[u])
" "$INGEST_DURATION")
sleep "$DURATION_SEC"

echo "==> generator should be done; settle for $SETTLE"
sleep "$(python3 -c "
import re,sys
v=sys.argv[1]; m=re.match(r'^(\d+)([smh])$',v); n,u=m.group(1),m.group(2)
print(int(n)*{'s':1,'m':60,'h':3600}[u])
" "$SETTLE")"

# Derive the ID-pool size from the profile so the driver's IDPool
# matches what the generator actually emitted. Falls back to 100K.
ID_POOL_SIZE=$(awk '/^[[:space:]]*request_id_cardinality:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$ROOT/$PROFILE")
ID_POOL_SIZE="${ID_POOL_SIZE:-100000}"
echo "==> running driver (id-pool-size=$ID_POOL_SIZE)"
"$ROOT/bin/driver" \
    --systems "$SYSTEMS" \
    --scenarios "$SCENARIOS" \
    --warmup "$WARMUP" \
    --measure "$MEASURE" \
    --run-id "$RUN_ID" \
    --id-pool-size "$ID_POOL_SIZE" \
    --clickhouse-addr "$CLICKHOUSE_ADDR" \
    --clickhouse-user "$CLICKHOUSE_USER" \
    --clickhouse-password "$CLICKHOUSE_PASSWORD" \
    --opensearch-addr "$OPENSEARCH_URL" \
    --opensearch-password "$OPENSEARCH_PASSWORD" \
    --ydb-endpoint "$YDB_ENDPOINT" \
    --out "$OUT"

echo "==> done. measurements: $(wc -l <"$OUT") lines"
echo "    file : $OUT"
echo "    head : $(head -1 "$OUT" | head -c 200)"

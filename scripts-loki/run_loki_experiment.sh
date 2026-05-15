#!/usr/bin/env bash
# Run on bench-loki-driver. Orchestrates one Loki experimental run:
#   1. Start the generator on bench-loki-loadgen (pushing OTLP gRPC
#      to otelcol there → otelcol forwards OTLP HTTP to Loki gateway).
#   2. Wait for the ingest window + a 30s settle.
#   3. Run the local driver with --systems loki against the gateway.
#   4. Write JSONL to results/<run-id>.<factor>.jsonl.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$PATH:/usr/local/go/bin:$HOME/go/bin"

set -a
# shellcheck disable=SC1090
source "$ROOT/.env.loki"
set +a

: "${LOADGEN_INTERNAL_IP:?}"
: "${LOKI_GATEWAY:?}"

RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"
INGEST_DURATION="${INGEST_DURATION:-3m}"
PROFILE="${PROFILE:-profiles/base.yaml}"
SETTLE="${SETTLE:-30s}"
WARMUP="${WARMUP:-3}"
MEASURE="${MEASURE:-10}"
FACTOR="${FACTOR:-default}"

SSH_KEY="$HOME/.ssh/bench"
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o BatchMode=yes -o ConnectTimeout=10 -i "$SSH_KEY")

mkdir -p "$ROOT/results"
OUT="$ROOT/results/${RUN_ID}.${FACTOR}.jsonl"

# Derive ID-pool size from the profile.
ID_POOL_SIZE=$(awk '/^[[:space:]]*request_id_cardinality:/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$ROOT/$PROFILE")
ID_POOL_SIZE="${ID_POOL_SIZE:-100000}"

echo "==> run-id   : $RUN_ID"
echo "==> profile  : $PROFILE"
echo "==> ingest   : $INGEST_DURATION on $LOADGEN_INTERNAL_IP → otelcol → $LOKI_GATEWAY"
echo "==> measure  : $MEASURE, warmup $WARMUP, id-pool $ID_POOL_SIZE"
echo "==> output   : $OUT"

# ---- launch generator on loadgen --------------------------------
echo "==> kicking off generator on $LOADGEN_INTERNAL_IP"
ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" "true"

# pkill any leftover and launch fresh.
ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" "pkill -x generator 2>/dev/null; sleep 1; true"

GEN_PID=$(ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" "bash -lc '
    cd /opt/bench
    nohup ./generator --profile profiles/$(basename "$PROFILE") \
        --mode otlp --endpoint localhost:4317 --insecure \
        --duration $INGEST_DURATION --workers 4 --stats-interval 30s \
        > /tmp/generator.log 2>&1 &
    echo \$!
'")
[[ -n "$GEN_PID" && "$GEN_PID" =~ ^[0-9]+$ ]] \
    || { echo "ERROR: failed to start generator" >&2; exit 1; }
echo "    generator pid $GEN_PID"

cleanup_generator() {
    ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" \
        "kill $GEN_PID 2>/dev/null; sleep 1; pkill -x generator 2>/dev/null; true" \
        >/dev/null 2>&1 || true
}
trap cleanup_generator EXIT

# Confirm it didn't immediately die.
sleep 2
ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" "kill -0 $GEN_PID 2>/dev/null" \
    || { echo "ERROR: generator died within 2s"; ssh "${SSH_OPTS[@]}" "ubuntu@$LOADGEN_INTERNAL_IP" "tail -30 /tmp/generator.log" >&2; exit 1; }

# ---- wait for ingest --------------------------------------------
DURATION_SEC=$(python3 -c "
import re,sys
v=sys.argv[1]; m=re.match(r'^(\d+)([smh])\$',v); n,u=m.group(1),m.group(2)
print(int(n)*{'s':1,'m':60,'h':3600}[u])
" "$INGEST_DURATION")
echo "==> waiting $INGEST_DURATION ($DURATION_SEC s) for ingest"
sleep "$DURATION_SEC"

SETTLE_SEC=$(python3 -c "
import re,sys
v=sys.argv[1]; m=re.match(r'^(\d+)([smh])\$',v); n,u=m.group(1),m.group(2)
print(int(n)*{'s':1,'m':60,'h':3600}[u])
" "$SETTLE")
echo "==> settle $SETTLE ($SETTLE_SEC s)"
sleep "$SETTLE_SEC"

# ---- run driver --------------------------------------------------
echo "==> driver"
"$ROOT/bin/driver" \
    --systems "loki" \
    --scenarios "Q1,Q2,Q3,Q4" \
    --warmup "$WARMUP" \
    --measure "$MEASURE" \
    --run-id "$RUN_ID" \
    --factor "$FACTOR" \
    --id-pool-size "$ID_POOL_SIZE" \
    --loki-url "$LOKI_GATEWAY" \
    --loki-tenant "${LOKI_TENANT:-bench}" \
    --out "$OUT"

echo
echo "==> done. measurements: $(wc -l <"$OUT") lines"
echo "    file : $OUT"

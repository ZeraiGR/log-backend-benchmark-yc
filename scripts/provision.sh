#!/usr/bin/env bash
# One-shot end-to-end provisioner. Walks the stand from "fresh tfvars"
# all the way to "experiment results on the laptop" via the SSH-bastion
# mode (driver_public_ip = true).
#
# Phases (re-runnable, idempotent):
#   1  preflight        — env, tools, tfvars, ssh key, current mode
#   2  terraform apply  — provisions or reconciles infra
#   3  dump env         — writes .env.bench from terraform output + tfvars
#   4  wait for SSH     — polls port 22 on the driver
#   5  sync project     — rsync over SSH
#   6  bootstrap driver — Go, ydb CLI, jq, YC CA bundle
#   7  apply schemas    — CH / OS / YDB DDL
#   8  internal SSH key — generated on driver, injected into tfvars, peers replaced
#   9  build binaries   — generator / driver / ydb-adapter
#   10 deploy peers     — scp + systemd on load-gen / otelcol / ydb-adapter
#   11 run experiment   — only if RUN_EXPERIMENT=1
#   12 fetch results    — rsync results/ back to laptop
#
# Knobs:
#   PROFILE=profiles/X.yaml       single profile to ingest (ignored if FULL_MATRIX=1)
#   INGEST_DURATION=5m            how long to push data through the pipeline (per profile)
#   FULL_MATRIX=1                 sweep every factor profile via run_full_matrix.sh
#   RUN_EXPERIMENT=0              skip the run + fetch phases entirely
#   SSH_KEY=~/.ssh/your-key       override the auto-detected SSH key
#   TFVARS=/path/to/tfvars        override tfvars path
#   LOG_FILE=/tmp/provision.log   override the tee'd log destination

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TFDIR="$ROOT/terraform"
TFVARS="${TFVARS:-$TFDIR/environments/bench/terraform.tfvars}"
LOG_FILE="${LOG_FILE:-/tmp/provision-$(date -u +%Y%m%dT%H%M%SZ).log}"
START_TIME=$(date +%s)

# ---- colours (auto-off when piped) ---------------------------------
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
else
    C_RESET= C_BOLD= C_DIM= C_BLUE= C_CYAN= C_GREEN= C_YELLOW= C_RED=
fi

# ---- log to file + console -----------------------------------------
exec > >(tee -a "$LOG_FILE") 2>&1

# ---- step counter + timing -----------------------------------------
TOTAL_STEPS=12
STEP_N=0
STEP_LABEL=""
STEP_START=0

human_dur() {
    local s=$1
    if (( s < 60 )); then echo "${s}s"
    else echo "$((s/60))m$((s%60))s"
    fi
}

step() {
    STEP_N=$((STEP_N + 1))
    STEP_LABEL="$1"
    STEP_START=$(date +%s)
    printf '\n%s%s[%d/%d]%s %s%s%s\n' \
        "$C_BOLD" "$C_BLUE" "$STEP_N" "$TOTAL_STEPS" "$C_RESET" \
        "$C_BOLD" "$STEP_LABEL" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "$(printf '─%.0s' $(seq 1 $((${#STEP_LABEL} + 8))))" "$C_RESET"
}

step_ok() {
    local d=$(( $(date +%s) - STEP_START ))
    printf '%s✓ %s%s %s(%s)%s\n' "$C_GREEN" "$STEP_LABEL" "$C_RESET" "$C_DIM" "$(human_dur "$d")" "$C_RESET"
}

info() { printf '  %s%s%s\n' "$C_CYAN" "$*" "$C_RESET"; }
warn() { printf '  %s⚠ %s%s\n' "$C_YELLOW" "$*" "$C_RESET" >&2; }

# stream <prefix> < … pipes stdin to stdout with a dim "│ " prefix on
# every line. Unbuffered (sed flushes per-line) so long-running steps
# show progress in real time. Used instead of `| grep …` to avoid
# block-buffering that made provision.sh look hung.
stream() {
    local prefix="${1:-│ }"
    sed -u "s/^/${C_DIM}${prefix}${C_RESET}/"
}

# retry <attempts> <sleep_sec> -- <cmd...>
# Re-runs the command up to <attempts> times if it exits non-zero,
# pausing <sleep_sec> seconds between tries. Used for Terraform API
# calls that hit transient `context deadline exceeded` errors on the
# YC managed-service refresh path.
retry() {
    local attempts="$1"; shift
    local pause="$1";    shift
    [[ "$1" == "--" ]]  && shift
    local n=1
    while true; do
        if "$@"; then return 0; fi
        if (( n >= attempts )); then
            warn "command failed after $n attempt(s): $*"
            return 1
        fi
        warn "attempt $n/$attempts failed; retrying in ${pause}s…"
        sleep "$pause"
        n=$((n + 1))
    done
}
die()  {
    local d=$(( $(date +%s) - STEP_START ))
    printf '\n%s✗ FAILED%s in step %s[%d/%d] %s%s after %s\n' \
        "$C_BOLD$C_RED" "$C_RESET" "$C_BOLD" "$STEP_N" "$TOTAL_STEPS" "$STEP_LABEL" "$C_RESET" \
        "$(human_dur "$d")" >&2
    printf '%s%s%s\n' "$C_RED" "$*" "$C_RESET" >&2
    printf '\nFull log: %s%s%s\n' "$C_DIM" "$LOG_FILE" "$C_RESET" >&2
    exit 1
}

trap 'rc=$?; die "line $LINENO (exit $rc) — last command: $BASH_COMMAND"' ERR
trap 'echo; warn "interrupted by user"; exit 130' INT

# ====================================================================
# Step 1 — preflight
# ====================================================================
step "preflight"

# Required Mac-side tools.
for tool in terraform yc jq rsync ssh python3; do
    if command -v "$tool" >/dev/null; then
        info "$tool: $(command -v "$tool")"
    else
        die "$tool not found in PATH (brew install $tool)"
    fi
done

[[ -f "$TFVARS" ]] || die "tfvars not found at $TFVARS — copy environments/bench/terraform.tfvars.example"

# SSH key auto-detect.
pick_ssh_key() {
    local candidates=(
        "${SSH_KEY:-}"
        "$HOME/.ssh/diploma-project-key"
        "$HOME/.ssh/diploma-project"
        "$HOME/.ssh/bench"
        "$HOME/.ssh/id_ed25519"
        "$HOME/.ssh/id_rsa"
    )
    for c in "${candidates[@]}"; do
        [[ -z "$c" ]] && continue
        if [[ -f "$c" ]]; then echo "$c"; return 0; fi
    done
    return 1
}
SSH_KEY="$(pick_ssh_key)" || die "no SSH private key found. Set SSH_KEY=~/.ssh/your-key"
info "ssh key: $SSH_KEY  (pub=${SSH_KEY}.pub)"

# Detect tfvars mode. If the key isn't present, fall back to the
# Terraform default (true). `|| true` keeps `set -e` from killing us
# when grep finds no match.
DRIVER_PUBLIC_IP=$(
    grep -E '^[[:space:]]*driver_public_ip' "$TFVARS" 2>/dev/null \
        | sed -E 's/^[^=]+=[[:space:]]*([a-zA-Z]+).*$/\1/' \
        | tr -d ' \t' \
        | head -1 \
        || true
)
DRIVER_PUBLIC_IP="${DRIVER_PUBLIC_IP:-true}"
info "driver_public_ip: $DRIVER_PUBLIC_IP"
if [[ "$DRIVER_PUBLIC_IP" != "true" ]]; then
    die "tfvars has driver_public_ip=false (serial-console mode). provision.sh is for SSH-bastion only. See README 'Fallback — Serial-console mode'."
fi

# Tfvars sanity (truncated previews; absent keys are skipped silently).
preview() { sed -E 's/("?.{4})[^"]*("?)/\1...\2/' <<<"$1"; }
for k in cloud_id folder_id ssh_pubkey; do
    v=$(grep -E "^[[:space:]]*${k}" "$TFVARS" 2>/dev/null | head -1 || true)
    [[ -n "$v" ]] && info "$(preview "$v")"
done

PROFILE="${PROFILE:-profiles/base.yaml}"
INGEST_DURATION="${INGEST_DURATION:-5m}"
RUN_EXPERIMENT="${RUN_EXPERIMENT:-1}"
FULL_MATRIX="${FULL_MATRIX:-0}"
if [[ "$FULL_MATRIX" == "1" ]]; then
    info "experiment   : FULL MATRIX (every profile in profiles/)"
else
    info "experiment   : single profile $PROFILE, ingest $INGEST_DURATION"
fi
info "run_experiment=$RUN_EXPERIMENT"
info "log file: $LOG_FILE"
step_ok

# ====================================================================
# Step 2 — terraform apply
# ====================================================================
step "terraform init + apply"
info "terraform init"
( cd "$TFDIR" && terraform init -input=false -upgrade=false ) 2>&1 | stream

# Run apply with up to 3 attempts so a transient YC MDB API timeout
# (context deadline exceeded on cluster refresh) doesn't kill the
# pipeline. Each retry pauses 20s.
tf_apply_once() {
    ( cd "$TFDIR" && terraform apply -input=false -auto-approve -var-file="$TFVARS" )
}
info "terraform apply (streaming, up to 3 attempts)…"
# Pipe to stream LIVE for the visible attempt, but force retry to
# also retry through the same pipeline. Implementation: run retry
# inside a subshell that writes to fd 1, fed into stream.
retry 3 20 -- tf_apply_once 2>&1 | stream

DRIVER_IP=$(cd "$TFDIR" && terraform output -raw driver_external_ip 2>/dev/null || true)
if [[ -z "$DRIVER_IP" || "$DRIVER_IP" == "null" ]]; then
    die "terraform produced no driver_external_ip. Most likely the vpc.externalAddressesCreation.rate quota is drained. Run scripts/check_rate_quota.sh, wait, or flip driver_public_ip=false and use the serial-console fallback."
fi
info "driver public IP : $DRIVER_IP"

# Peer internal IPs: passed as env vars to deploy_peers + the experiment
# runner so they don't depend on Yandex Cloud's automatic DNS (which
# publishes the Linux hostname, not the resource name).
LOAD_GEN_IP=$(cd "$TFDIR" && terraform output -raw load_gen_ip 2>/dev/null || true)
OTELCOL_IP=$(cd "$TFDIR" && terraform output -raw otelcol_ip 2>/dev/null || true)
YDB_ADAPTER_IP=$(cd "$TFDIR" && terraform output -raw ydb_adapter_ip 2>/dev/null || true)
[[ -n "$LOAD_GEN_IP" && -n "$OTELCOL_IP" && -n "$YDB_ADAPTER_IP" ]] \
    || die "terraform did not emit one of load_gen_ip / otelcol_ip / ydb_adapter_ip. If you applied an older version of outputs.tf, run 'cd terraform && terraform apply -var-file=environments/bench/terraform.tfvars' to refresh the output list."
info "load-gen IP      : $LOAD_GEN_IP"
info "otelcol IP       : $OTELCOL_IP"
info "ydb-adapter IP   : $YDB_ADAPTER_IP"
step_ok

# ====================================================================
# Step 3 — dump_env
# ====================================================================
step "dump_env (.env.bench)"
"$ROOT/scripts/dump_env.sh"
[[ -f "$ROOT/.env.bench" ]] || die ".env.bench wasn't created"
info ".env.bench size: $(wc -c <"$ROOT/.env.bench") bytes"
step_ok

# ====================================================================
# Step 4 — wait for SSH
# ====================================================================
step "wait for SSH (ubuntu@$DRIVER_IP)"
attempts=60
for i in $(seq 1 "$attempts"); do
    if ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new \
            -o ConnectTimeout=3 -o BatchMode=yes \
            "ubuntu@$DRIVER_IP" "true" 2>/dev/null; then
        info "reachable after ${i}s"
        break
    fi
    if [[ $((i % 5)) -eq 0 ]]; then info "still waiting… ${i}/${attempts}"; fi
    if [[ $i -eq $attempts ]]; then
        die "ssh to ubuntu@$DRIVER_IP timed out after $((attempts*2))s. Check that ssh_pubkey in tfvars matches ${SSH_KEY}.pub."
    fi
    sleep 2
done

DRV() { ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new "ubuntu@$DRIVER_IP" "$@"; }
DRV_HOSTNAME=$(DRV "hostname")
info "remote hostname: $DRV_HOSTNAME"
step_ok

# ====================================================================
# Step 5 — sync project
# ====================================================================
step "sync project (rsync)"
SSH_KEY="$SSH_KEY" "$ROOT/scripts/sync_to_driver.sh" 2>&1 | stream
step_ok

# ====================================================================
# Step 6 — bootstrap driver
# ====================================================================
step "bootstrap_driver (Go, ydb CLI, jq, YC CA)"
DRV "cd hot-logs-bench && bash scripts/bootstrap_driver.sh" 2>&1 | stream
step_ok

# ====================================================================
# Step 7 — apply schemas
# ====================================================================
step "apply_schemas (CH / OS / YDB)"
TOKEN=$(yc iam create-token)
DRV "cd hot-logs-bench && IAM_TOKEN='$TOKEN' BENCH_ENV=./.env.bench bash scripts/apply_schemas.sh" 2>&1 \
    | stream
step_ok

# ====================================================================
# Step 8 — internal SSH key + reapply for peers
# ====================================================================
step "internal SSH key (driver→peers)"
INTERNAL_PUBKEY=$(DRV "cd hot-logs-bench && bash scripts/setup_internal_ssh.sh" \
    | grep -E '^ssh-' | head -1)
[[ -n "$INTERNAL_PUBKEY" ]] || die "setup_internal_ssh.sh did not print a public key"
info "driver pubkey: ${INTERNAL_PUBKEY:0:50}…"

if grep -qF "$INTERNAL_PUBKEY" "$TFVARS"; then
    info "tfvars already contains the driver pubkey; no peer replace needed"
else
    info "injecting driver pubkey into tfvars and re-applying peers"
    python3 - "$TFVARS" "$INTERNAL_PUBKEY" <<'PY'
import re, sys, pathlib
path = pathlib.Path(sys.argv[1])
key  = sys.argv[2]
text = path.read_text()
m = re.search(r'(ssh_pubkey\s*=\s*)(.*?)(\n(?:[a-z_]+\s*=)|$)', text, re.DOTALL)
if not m:
    sys.exit("could not find ssh_pubkey assignment")
value = m.group(2).strip()
if value.startswith('"') and value.endswith('"'):
    existing = [value.strip('"')]
elif value.startswith('<<-EOT') or value.startswith('<<EOT'):
    body = re.search(r'<<-?EOT\n(.*?)\n\s*EOT', value, re.DOTALL).group(1)
    existing = [l.strip() for l in body.splitlines() if l.strip()]
else:
    existing = [value.strip()]
if key in existing:
    sys.exit(0)
existing.append(key)
new_block = "<<-EOT\n" + "\n".join("  " + k for k in existing) + "\nEOT"
text = text[:m.start(2)] + new_block + text[m.end(2):]
path.write_text(text)
print(f"  injected key {key[:30]}… into ssh_pubkey")
PY
    tf_apply_peers() {
        ( cd "$TFDIR" && terraform apply -input=false -auto-approve -var-file="$TFVARS" \
            -replace=module.vms.yandex_compute_instance.load_gen \
            -replace=module.vms.yandex_compute_instance.otelcol \
            -replace=module.vms.yandex_compute_instance.ydb_adapter )
    }
    retry 3 20 -- tf_apply_peers 2>&1 | stream
    info "waiting 20s for peers to finish cloud-init"
    sleep 20
fi
step_ok

# ====================================================================
# Step 9 — build binaries
# ====================================================================
step "build_binaries on driver"
DRV "cd hot-logs-bench && bash scripts/build_binaries.sh" 2>&1 | stream
step_ok

# ====================================================================
# Step 10 — deploy peers
# ====================================================================
step "deploy_peers (load-gen / otelcol / ydb-adapter)"
# Nuke the driver's stale known_hosts_bench so previous-generation
# host keys from recreated peer VMs don't trip ssh.
DRV "rm -f ~/.ssh/known_hosts_bench || true" >/dev/null 2>&1
DRV "cd hot-logs-bench && LOAD_GEN_HOST='$LOAD_GEN_IP' OTELCOL_HOST='$OTELCOL_IP' YDB_ADAPTER_HOST='$YDB_ADAPTER_IP' bash scripts/deploy_peers.sh" 2>&1 \
    | stream

# Health check (uses internal IPs — no DNS dependency).
if DRV "ssh -i ~/.ssh/bench -o StrictHostKeyChecking=accept-new ubuntu@$OTELCOL_IP systemctl is-active otelcol" 2>/dev/null | grep -q active; then
    info "otelcol     ($OTELCOL_IP): active"
else
    warn "otelcol not active — check 'ssh -i ~/.ssh/bench ubuntu@$OTELCOL_IP journalctl -u otelcol -n 50'"
fi
if DRV "ssh -i ~/.ssh/bench -o StrictHostKeyChecking=accept-new ubuntu@$YDB_ADAPTER_IP systemctl is-active ydb-adapter" 2>/dev/null | grep -q active; then
    info "ydb-adapter ($YDB_ADAPTER_IP): active"
else
    warn "ydb-adapter not active — check 'ssh -i ~/.ssh/bench ubuntu@$YDB_ADAPTER_IP journalctl -u ydb-adapter -n 50'"
fi
step_ok

# ====================================================================
# Step 11 — run experiment
# ====================================================================
if [[ "$RUN_EXPERIMENT" == "1" ]]; then
    if [[ "$FULL_MATRIX" == "1" ]]; then
        step "run experiment (FULL MATRIX)"
        # Pipefail-friendly: tee through grep but preserve the
        # underlying ssh exit code via PIPESTATUS.
        DRV "cd hot-logs-bench && \
             INGEST_DURATION=$INGEST_DURATION \
             LOAD_GEN_HOST='$LOAD_GEN_IP' \
             OTELCOL_HOST='$OTELCOL_IP' \
             YDB_ADAPTER_HOST='$YDB_ADAPTER_IP' \
             bash scripts/run_full_matrix.sh" 2>&1 | stream
    else
        step "run experiment (PROFILE=$PROFILE INGEST=$INGEST_DURATION)"
        DRV "cd hot-logs-bench && \
             INGEST_DURATION=$INGEST_DURATION \
             PROFILE=$PROFILE \
             LOAD_GEN_HOST='$LOAD_GEN_IP' \
             OTELCOL_HOST='$OTELCOL_IP' \
             YDB_ADAPTER_HOST='$YDB_ADAPTER_IP' \
             bash scripts/run_distributed_experiment.sh" 2>&1 | stream
    fi
    step_ok
else
    step "skipped: RUN_EXPERIMENT=0"
    info "run later with: ./scripts/ssh_driver.sh \"cd hot-logs-bench && bash scripts/run_full_matrix.sh\""
    step_ok
fi

# ====================================================================
# Step 12 — fetch results
# ====================================================================
if [[ "$RUN_EXPERIMENT" == "1" ]]; then
    step "fetch results to Mac"
    SSH_KEY="$SSH_KEY" "$ROOT/scripts/fetch_results.sh" 2>&1 | stream
    LATEST=$(ls -t "$ROOT"/results/*.jsonl 2>/dev/null | head -1 || true)
    if [[ -n "$LATEST" ]]; then
        info "latest file : $LATEST"
        info "measurements: $(wc -l <"$LATEST")"
        info "first line  :"
        head -1 "$LATEST" | sed 's/^/    /'
    fi
    step_ok
else
    step "skipped: RUN_EXPERIMENT=0"
    step_ok
fi

# ---- summary -------------------------------------------------------
TOTAL=$(( $(date +%s) - START_TIME ))
echo
printf '%s%s━━ done in %s ━━%s\n' "$C_BOLD" "$C_GREEN" "$(human_dur "$TOTAL")" "$C_RESET"
printf '  driver IP : %s\n' "$DRIVER_IP"
printf '  log file  : %s\n' "$LOG_FILE"
printf '  next      : ssh -i %s ubuntu@%s\n' "$SSH_KEY" "$DRIVER_IP"

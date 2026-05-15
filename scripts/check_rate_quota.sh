#!/usr/bin/env bash
# Probe vpc.externalAddressesCreation.rate state. The yc quota-manager
# API does not expose rate quotas, so the only reliable check is to
# try creating an external IP and observe whether YC accepts it.
#
# Usage:
#   ./scripts/check_rate_quota.sh                # one probe, then clean up
#   ./scripts/check_rate_quota.sh --rapid 5      # five probes back-to-back
#   ZONE=ru-central1-b ./scripts/check_rate_quota.sh
#
# Each probe consumes one unit of the rate budget. Default rate budget
# is small (a handful per minute), so don't run --rapid with N > 5
# unless you actually want to drain it for testing.
set -euo pipefail

ZONE="${ZONE:-ru-central1-a}"
RAPID="${RAPID:-1}"
DELAY="${DELAY:-2}"          # seconds between probes when --rapid > 1
LABEL="rate-probe-$$"        # PID-tagged so a script crash leaves a recognisable resource

if ! command -v yc >/dev/null; then
    echo "ERROR: yc CLI not found" >&2
    exit 1
fi
if ! command -v jq >/dev/null; then
    echo "ERROR: jq not found (brew install jq)" >&2
    exit 1
fi

# Parse flags.
while [[ $# -gt 0 ]]; do
    case "$1" in
        --rapid)  RAPID="${2:?--rapid requires N}"; shift 2 ;;
        --delay)  DELAY="${2:?--delay requires seconds}"; shift 2 ;;
        --zone)   ZONE="${2:?--zone requires id}"; shift 2 ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0 ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done

CREATED=()
cleanup() {
    if [[ ${#CREATED[@]} -gt 0 ]]; then
        echo
        echo "==> cleanup: deleting probe IPs"
        for ID in "${CREATED[@]}"; do
            yc vpc address delete "$ID" 2>/dev/null && echo "    deleted $ID" || echo "    skip   $ID (already gone?)"
        done
    fi
}
trap cleanup EXIT INT TERM

probe_once() {
    local n="$1"
    local out
    out=$(yc vpc address create \
            --external-ipv4 zone="$ZONE" \
            --labels "purpose=$LABEL" \
            --format json 2>&1) || true

    local id
    id=$(jq -r '.id // empty' <<<"$out" 2>/dev/null || true)

    if [[ -n "$id" ]]; then
        CREATED+=("$id")
        local ip
        ip=$(jq -r '.external_ipv4_address.address // empty' <<<"$out")
        printf "  probe %d/%-3d  ✅ rate has budget   id=%s ip=%s\n" "$n" "$RAPID" "$id" "$ip"
        return 0
    fi

    # Detect the specific rate-limit error vs other failures.
    if grep -qi 'externalAddressesCreation.rate\|RESOURCE_EXHAUSTED' <<<"$out"; then
        printf "  probe %d/%-3d  ❌ rate quota DRAINED\n" "$n" "$RAPID"
        printf "     server message: %s\n" "$(echo "$out" | head -c 200)"
        return 2
    fi

    printf "  probe %d/%-3d  ⚠️  unexpected failure\n" "$n" "$RAPID"
    printf "     %s\n" "$(echo "$out" | head -c 200)"
    return 1
}

echo "==> probing vpc.externalAddressesCreation.rate (zone=$ZONE, count=$RAPID)"
ok=0
drained=0
for i in $(seq 1 "$RAPID"); do
    if probe_once "$i"; then
        ok=$((ok+1))
    else
        rc=$?
        if [[ $rc -eq 2 ]]; then
            drained=$((drained+1))
            break
        fi
    fi
    if [[ $i -lt $RAPID ]]; then
        sleep "$DELAY"
    fi
done

echo
echo "==> result: $ok succeeded, $drained drained, ${#CREATED[@]} probe IPs to clean up"
if [[ $drained -gt 0 ]]; then
    echo "    rate window is exhausted. Wait ~30-60 minutes before terraform apply,"
    echo "    or request a quota increase in the YC console under Cloud quotas."
    exit 3
fi
echo "    rate quota has budget — terraform apply should succeed."

#!/usr/bin/env bash
# Restart OpenBao node(s) and measure recovery from docker logs.
#
# Default TARGET=active restarts the current active node (failover). The
# expensive path is the *new* active's post-unseal — not the restarted
# standby. We measure the node that logs "acquired lock" after the restart.
#
# Usage:
#   ./scripts/measure-post-unseal.sh              # failover active; time new active
#   TARGET=all ./scripts/measure-post-unseal.sh    # rolling bao3→bao2→bao1
#   TARGET=bao1 ./scripts/measure-post-unseal.sh  # restart that node; time its post-unseal
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

TARGET="${TARGET:-active}"
SETTLE_SECS="${SETTLE_SECS:-5}"
WAIT_SECS="${WAIT_SECS:-300}"

ts_delta() {
  python3 - "$@" <<'PY'
import sys
from datetime import datetime, timezone

def parse(ts: str) -> datetime:
    ts = ts.strip()
    if ts.endswith("Z"):
        ts = ts[:-1] + "+00:00"
    return datetime.fromisoformat(ts).astimezone(timezone.utc)

vals = [parse(a) for a in sys.argv[1:]]
print(f"{(vals[-1] - vals[0]).total_seconds():.3f}")
PY
}

log_ts() {
  # First matching log line timestamp at-or-after since, or empty.
  local cid=$1 since=$2 needle=$3
  docker logs --since "${since}" "${cid}" 2>&1 \
    | grep -F "${needle}" \
    | sed -n 's/^\([0-9T:.-]*Z\).*/\1/p' \
    | head -n1 || true
}

log_ts_last() {
  local cid=$1 since=$2 needle=$3
  docker logs --since "${since}" "${cid}" 2>&1 \
    | grep -F "${needle}" \
    | sed -n 's/^\([0-9T:.-]*Z\).*/\1/p' \
    | tail -n1 || true
}

wait_for_needle() {
  local cid=$1 since=$2 needle=$3 deadline=$4
  local ts=""
  while (( SECONDS < deadline )); do
    ts="$(log_ts "${cid}" "${since}" "${needle}")"
    if [[ -n "${ts}" ]]; then
      echo "${ts}"
      return 0
    fi
    sleep 1
  done
  return 1
}

print_node_metrics() {
  local label=$1 cid=$2 since=$3 role_hint=$4
  local unsealed_ts lock_ts start_ts complete_ts entities_ts
  unsealed_ts="$(log_ts "${cid}" "${since}" 'vault is unsealed')"
  lock_ts="$(log_ts "${cid}" "${since}" 'acquired lock, enabling active operation')"
  start_ts="$(log_ts "${cid}" "${since}" 'post-unseal setup starting')"
  complete_ts="$(log_ts_last "${cid}" "${since}" 'post-unseal setup complete')"
  entities_ts="$(log_ts_last "${cid}" "${since}" 'entities restored')"

  printf '%s role_hint=%s\n' "${label}" "${role_hint}"
  printf '  unsealed=%s\n' "${unsealed_ts:-none}"
  printf '  acquired_lock=%s\n' "${lock_ts:-none}"
  printf '  post_unseal_start=%s\n' "${start_ts:-none}"
  printf '  entities_restored=%s\n' "${entities_ts:-none}"
  printf '  post_unseal_complete=%s\n' "${complete_ts:-none}"

  if [[ -n "${start_ts}" && -n "${complete_ts}" ]]; then
    printf '  post_unseal_seconds=%s\n' "$(ts_delta "${start_ts}" "${complete_ts}")"
  fi
  if [[ -n "${lock_ts}" && -n "${complete_ts}" ]]; then
    printf '  active_recovery_seconds=%s  (acquired_lock → post_unseal_complete)\n' \
      "$(ts_delta "${lock_ts}" "${complete_ts}")"
  fi
  if [[ -n "${unsealed_ts}" && -n "${complete_ts}" ]]; then
    printf '  unseal_to_ready_seconds=%s  (unsealed → post_unseal_complete)\n' \
      "$(ts_delta "${unsealed_ts}" "${complete_ts}")"
  fi
}

restart_and_measure_failover() {
  local old_active=$1
  local cid since wall_start deadline
  cid="$("${COMPOSE[@]}" ps -q "${old_active}")"
  [[ -n "${cid}" ]] || { echo "no container for ${old_active}" >&2; return 1; }

  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  wall_start=$SECONDS
  echo "==> restart active ${old_active} (failover measure; log since ${since})"
  docker restart "${cid}" >/dev/null
  sleep 1
  unseal_node "${old_active}"

  deadline=$((SECONDS + WAIT_SECS))
  echo "==> waiting for a node to acquire leadership (up to ${WAIT_SECS}s)"
  local new_active="" lock_ts=""
  while (( SECONDS < deadline )); do
    local node
    for node in "${NODES[@]}"; do
      local ncid
      ncid="$("${COMPOSE[@]}" ps -q "${node}")"
      [[ -n "${ncid}" ]] || continue
      lock_ts="$(log_ts "${ncid}" "${since}" 'acquired lock, enabling active operation')"
      if [[ -n "${lock_ts}" ]]; then
        new_active="${node}"
        break 2
      fi
    done
    sleep 1
  done

  if [[ -z "${new_active}" ]]; then
    echo "timed out waiting for leadership acquisition after restarting ${old_active}" >&2
    "${SCRIPT_DIR}/status.sh" || true
    return 1
  fi

  local new_cid
  new_cid="$("${COMPOSE[@]}" ps -q "${new_active}")"
  echo "==> new active candidate ${new_active} (lock at ${lock_ts}); waiting for post-unseal complete"
  if ! wait_for_needle "${new_cid}" "${since}" 'post-unseal setup complete' "${deadline}" >/dev/null; then
    echo "${new_active}: timed out waiting for post-unseal setup complete" >&2
    print_node_metrics "${new_active}" "${new_cid}" "${since}" "active?"
    return 1
  fi

  local wall
  wall=$((SECONDS - wall_start))
  echo "==> metrics (new active after failover)"
  print_node_metrics "${new_active}" "${new_cid}" "${since}" "active"
  echo "==> metrics (restarted node; usually standby path)"
  print_node_metrics "${old_active}" "${cid}" "${since}" "restarted"
  printf 'wall_clock_seconds=%s\n' "${wall}"
}

restart_node_self() {
  local node=$1
  local cid since wall_start deadline
  cid="$("${COMPOSE[@]}" ps -q "${node}")"
  [[ -n "${cid}" ]] || { echo "no container for ${node}" >&2; return 1; }

  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  wall_start=$SECONDS
  echo "==> restart ${node} (self measure; log since ${since})"
  docker restart "${cid}" >/dev/null
  sleep 1
  unseal_node "${node}"

  deadline=$((SECONDS + WAIT_SECS))
  if ! wait_for_needle "${cid}" "${since}" 'post-unseal setup complete' "${deadline}" >/dev/null; then
    echo "${node}: timed out waiting for post-unseal setup complete" >&2
    print_node_metrics "${node}" "${cid}" "${since}" "unknown"
    return 1
  fi

  local wall
  wall=$((SECONDS - wall_start))
  print_node_metrics "${node}" "${cid}" "${since}" "self"
  printf 'wall_clock_seconds=%s\n' "${wall}"
}

case "${TARGET}" in
  active)
    old="$(find_active)" || { echo "no active node" >&2; exit 1; }
    restart_and_measure_failover "${old}"
    ;;
  all)
    for node in bao3 bao2 bao1; do
      restart_node_self "${node}"
      sleep "${SETTLE_SECS}"
    done
    ;;
  bao1|bao2|bao3)
    restart_node_self "${TARGET}"
    ;;
  *)
    echo "TARGET must be active|all|bao1|bao2|bao3" >&2
    exit 1
    ;;
esac

sleep "${SETTLE_SECS}"
echo "==> final status"
"${SCRIPT_DIR}/status.sh"

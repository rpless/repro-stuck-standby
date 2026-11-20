#!/usr/bin/env bash
# Break one standby's cluster RPC around failover.
#
# 1. Partition both standbys from :8201 (Postgres HA lock still works).
# 2. Kill the active; one standby wins the lock and becomes active.
# 3. Keep the loser partitioned from the new active so StreamInvalidations fails.
# 4. Restore the network and check for sticky-after-heal; if not, leave the
#    partition in place (reliable broken standby).
#
# Env: BLACKHOLE_SECS (15), CHAOS_ATTEMPTS (6), STICKY_WAIT_SECS (25)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

BLACKHOLE_SECS="${BLACKHOLE_SECS:-15}"
CHAOS_ATTEMPTS="${CHAOS_ATTEMPTS:-6}"
STICKY_WAIT_SECS="${STICKY_WAIT_SECS:-25}"

leader_cluster_addr() {
  leader_json "$1" | jq -r '.leader_cluster_address // empty'
}

standby_forward_broken() {
  local standby=$1 root body code
  [[ -f "${DATA_DIR}/root_token" ]] || return 1
  root="$(cat "${DATA_DIR}/root_token")"
  body="$("${CURL_BIN}" -sS --max-time 5 -X GET -H "X-Vault-Token: ${root}" \
    -w '\n%{http_code}' "$(node_url "${standby}")/v1/sys/mounts" 2>/dev/null || echo -e '\n000')"
  code="$(echo "${body}" | tail -n1)"
  [[ "${code}" == "500" ]] && echo "${body}" | grep -q 'active cluster node not found'
}

is_sticky() {
  local standby=$1 active=$2
  [[ "$(node_role "${active}")" == "active" ]] || return 1
  [[ "$(node_role "${standby}")" == "standby" ]] || return 1
  standby_forward_broken "${standby}" && return 0
  [[ -z "$(leader_cluster_addr "${standby}")" ]]
}

flush_out() {
  "${COMPOSE[@]}" exec -T "$1" iptables -F OUTPUT 2>/dev/null || true
}

# DROP/REJECT cluster RPC from src -> dst:8201 (dst by compose service name → IP).
blackhole() {
  local src=$1 dst=$2
  local ip
  ip="$(node_ipv4 "${dst}")"
  "${COMPOSE[@]}" exec -T "${src}" iptables -I OUTPUT 1 -p tcp -d "${ip}" --dport 8201 \
    -j REJECT --reject-with tcp-reset
  "${COMPOSE[@]}" exec -T "${src}" iptables -I OUTPUT 1 -p tcp -d "${ip}" --dport 8201 -j DROP
  echo "    blackhole ${src} -> ${dst} (${ip}):8201"
}

save_blackhole_state() {
  local src=$1 dst=$2
  mkdir -p "${DATA_DIR}"
  printf '%s %s %s\n' "${src}" "${dst}" "$(node_ipv4 "${dst}")" > "${DATA_DIR}/blackhole.state"
}

unseal_if_needed() {
  local node=$1 role
  role="$(node_role "${node}" 2>/dev/null || echo down)"
  [[ "${role}" == "sealed" || "${role}" == "down" ]] || return 0
  local deadline=$((SECONDS + 45))
  while (( SECONDS < deadline )); do
    if "${CURL_BIN}" -sf --max-time 2 -X GET \
      "$(node_url "${node}")/v1/sys/health?standbyok=true&uninitcode=200&sealedcode=200" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  unseal_node "${node}" || true
}

start_stopped() {
  local node=$1 cid
  cid="$("${COMPOSE[@]}" ps -q -a "${node}")"
  if [[ "$(docker inspect -f '{{.State.Running}}' "${cid}")" != "true" ]]; then
    echo "    starting ${node}"
    "${COMPOSE[@]}" start "${node}" >/dev/null
    unseal_if_needed "${node}"
  fi
}

wait_new_active() {
  local previous=$1 deadline=$((SECONDS + 120)) node
  while (( SECONDS < deadline )); do
    for node in "${NODES[@]}"; do
      [[ "${node}" == "${previous}" ]] && continue
      if [[ "$(node_role "${node}" 2>/dev/null || echo down)" == "active" ]]; then
        echo "${node}"
        return 0
      fi
    done
    sleep 1
  done
  return 1
}

report_success() {
  local standby=$1 active=$2 kind=$3
  echo
  echo "REPRO (${kind}): ${standby} broken; active=${active}"
  "${SCRIPT_DIR}/status.sh"
  echo
  echo "  /usr/bin/curl -sS -X GET -H \"X-Vault-Token: \$(cat .data/root_token)\" \\"
  echo "    http://127.0.0.1:$(node_host_port "${standby}")/v1/sys/mounts"
  echo "  docker compose logs --since=3m ${standby} | grep -E 'failed to begin streaming|no GRPC client|tls:'"
  echo "heal: ./scripts/up.sh"
  exit 0
}

mkdir -p "${DATA_DIR}"
for node in "${NODES[@]}"; do flush_out "${node}"; done
rm -f "${DATA_DIR}/blackhole.state"

echo "==> chaos: partitioned failover"
echo "    attempts=${CHAOS_ATTEMPTS} blackhole=${BLACKHOLE_SECS}s sticky_wait=${STICKY_WAIT_SECS}s"
"${SCRIPT_DIR}/status.sh"
echo

for ((i = 1; i <= CHAOS_ATTEMPTS; i++)); do
  echo "-------- attempt ${i}/${CHAOS_ATTEMPTS} --------"

  for node in "${NODES[@]}"; do
    flush_out "${node}"
    start_stopped "${node}"
    unseal_if_needed "${node}"
  done
  sleep 2

  active="$(find_active)" || { echo "no active" >&2; exit 1; }
  standbys=()
  for node in "${NODES[@]}"; do
    [[ "${node}" == "${active}" ]] && continue
    standbys+=("${node}")
  done
  echo "    active=${active} standbys=${standbys[*]}"

  # Partition every non-active node from every other node's :8201.
  for src in "${standbys[@]}"; do
    for dst in "${NODES[@]}"; do
      [[ "${src}" == "${dst}" ]] && continue
      blackhole "${src}" "${dst}"
    done
  done

  echo "    docker kill ${active}"
  docker kill "$("${COMPOSE[@]}" ps -q "${active}")" >/dev/null

  new_active="$(wait_new_active "${active}")" || {
    echo "    no new active" >&2
    for node in "${NODES[@]}"; do flush_out "${node}"; done
    start_stopped "${active}"
    continue
  }
  echo "    new active=${new_active}"

  # New active should not stay partitioned from itself/peers for API health.
  flush_out "${new_active}"

  victim=""
  for node in "${standbys[@]}"; do
    if [[ "${node}" != "${new_active}" ]]; then
      victim="${node}"
      break
    fi
  done
  [[ -n "${victim}" ]] || { echo "    no victim standby" >&2; continue; }
  echo "    victim=${victim} (still partitioned from ${new_active})"
  save_blackhole_state "${victim}" "${new_active}"

  echo "    holding ${BLACKHOLE_SECS}s..."
  sleep "${BLACKHOLE_SECS}"
  errs="$("${COMPOSE[@]}" logs --no-color --since "${BLACKHOLE_SECS}s" "${victim}" 2>/dev/null \
    | grep -c 'failed to begin streaming invalidations' || true)"
  echo "    invalidation errors on ${victim}: ${errs}"

  echo "    restoring network on ${victim}..."
  flush_out "${victim}"
  rm -f "${DATA_DIR}/blackhole.state"

  deadline=$((SECONDS + STICKY_WAIT_SECS))
  while (( SECONDS < deadline )); do
    if is_sticky "${victim}" "${new_active}"; then
      start_stopped "${active}"
      report_success "${victim}" "${new_active}" "sticky-after-heal"
    fi
    sleep 2
  done

  echo "    not sticky after heal; leaving partition in place"
  blackhole "${victim}" "${new_active}"
  save_blackhole_state "${victim}" "${new_active}"
  sleep 3
  if standby_forward_broken "${victim}" || [[ -z "$(leader_cluster_addr "${victim}")" ]]; then
    start_stopped "${active}"
    report_success "${victim}" "${new_active}" "partition-left-in-place"
  fi

  echo "    attempt produced no broken standby; retrying"
  for node in "${NODES[@]}"; do flush_out "${node}"; done
  start_stopped "${active}"
done

echo "no repro after ${CHAOS_ATTEMPTS} attempts"
"${SCRIPT_DIR}/status.sh"
exit 1

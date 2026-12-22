#!/usr/bin/env bash
# Add or clear artificial RTT from OpenBao nodes to Postgres (cross-DC stand-in).
#
# Usage:
#   DELAY_MS=10 ./scripts/pg-latency.sh on
#   ./scripts/pg-latency.sh off
#   ./scripts/pg-latency.sh status
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

ACTION="${1:-status}"
DELAY_MS="${DELAY_MS:-10}"

pg_ip() {
  local cid
  cid="$("${COMPOSE[@]}" ps -q postgres)"
  [[ -n "${cid}" ]] || { echo "postgres not running" >&2; return 1; }
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${cid}"
}

clear_delay() {
  local node
  for node in "${NODES[@]}"; do
    "${COMPOSE[@]}" exec -T "${node}" sh -c 'tc qdisc del dev eth0 root 2>/dev/null || true'
  done
}

case "${ACTION}" in
  off)
    clear_delay
    echo "cleared tc delay on ${NODES[*]}"
    ;;
  on)
    clear_delay
    local_ip="$(pg_ip)"
    echo "==> delay ${DELAY_MS}ms to postgres ${local_ip}:5432 on ${NODES[*]}"
    for node in "${NODES[@]}"; do
      # One shared root qdisc with a filter for PG only.
      "${COMPOSE[@]}" exec -T "${node}" sh -c "
        tc qdisc add dev eth0 root handle 1: prio
        tc qdisc add dev eth0 parent 1:3 handle 30: netem delay ${DELAY_MS}ms
        tc filter add dev eth0 protocol ip parent 1:0 prio 3 u32 \
          match ip dst ${local_ip}/32 match ip dport 5432 0xffff flowid 1:3
      "
    done
    echo "done"
    ;;
  status)
    for node in "${NODES[@]}"; do
      echo "==> ${node}"
      "${COMPOSE[@]}" exec -T "${node}" tc qdisc show dev eth0 || true
    done
    ;;
  *)
    echo "usage: $0 on|off|status" >&2
    exit 1
    ;;
esac

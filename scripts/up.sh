#!/usr/bin/env bash
# Start (or heal) the 3-node HA cluster: compose up, init once, unseal, wait.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools
mkdir -p "${DATA_DIR}"

clear_blackhole || true

echo "==> docker compose up --build"
("${COMPOSE[@]}" up -d --build)
("${COMPOSE[@]}" up -d --wait) || true
wait_for_listeners 180

# Fresh postgres (e.g. after compose down -v) leaves .data/init.json stale.
cluster_initialized() {
  local body
  body="$("${CURL_BIN}" -sS --max-time 5 -X GET "$(node_url bao1)/v1/sys/seal-status" 2>/dev/null || echo '{}')"
  [[ "$(echo "${body}" | jq -r '.initialized // false')" == "true" ]]
}

if ! cluster_initialized; then
  if [[ -f "${INIT_JSON}" ]]; then
    echo "==> storage is uninitialized; ignoring stale ${INIT_JSON}"
    rm -f "${INIT_JSON}" "${DATA_DIR}/root_token"
  fi
  echo "==> init on bao1 (1 share / threshold 1)"
  bao_put "$(node_url bao1)/v1/sys/init" \
    --header 'Content-Type: application/json' \
    --data '{"secret_shares":1,"secret_threshold":1}' | jq . > "${INIT_JSON}"
  chmod 600 "${INIT_JSON}"
  echo "wrote ${INIT_JSON}"
else
  if [[ ! -f "${INIT_JSON}" ]]; then
    echo "cluster is initialized but ${INIT_JSON} is missing; cannot unseal" >&2
    exit 1
  fi
  echo "==> reusing ${INIT_JSON}"
fi

jq -r '.root_token' "${INIT_JSON}" > "${DATA_DIR}/root_token"
chmod 600 "${DATA_DIR}/root_token"

echo "==> unseal all"
for node in "${NODES[@]}"; do
  cid="$("${COMPOSE[@]}" ps -q -a "${node}" 2>/dev/null || true)"
  if [[ -n "${cid}" && "$(docker inspect -f '{{.State.Running}}' "${cid}")" != "true" ]]; then
    echo "starting ${node}"
    "${COMPOSE[@]}" start "${node}" >/dev/null
  fi
done
wait_for_listeners 90 || true
for node in "${NODES[@]}"; do
  unseal_node "${node}"
done

echo "==> wait for 1 active + 2 standbys"
deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  active=0 standby=0 sealed=0 other=0
  for node in "${NODES[@]}"; do
    case "$(node_role "${node}")" in
      active) active=$((active + 1)) ;;
      standby) standby=$((standby + 1)) ;;
      sealed) sealed=$((sealed + 1)) ;;
      *) other=$((other + 1)) ;;
    esac
  done
  echo "active=${active} standby=${standby} sealed=${sealed} other=${other}"
  if (( active == 1 && standby == 2 )); then
    echo "==> HA ready"
    "${SCRIPT_DIR}/status.sh"
    echo "next: ./scripts/chaos.sh"
    exit 0
  fi
  if (( sealed > 0 )); then
    for node in "${NODES[@]}"; do
      if [[ "$(node_role "${node}")" == "sealed" ]]; then
        unseal_node "${node}" || true
      fi
    done
  fi
  if (( other == 3 )); then
    echo "all nodes uninitialized/down; re-run after fixing storage/.data" >&2
    "${SCRIPT_DIR}/status.sh" || true
    exit 1
  fi
  sleep 3
done

echo "timeout waiting for HA" >&2
"${SCRIPT_DIR}/status.sh" || true
exit 1

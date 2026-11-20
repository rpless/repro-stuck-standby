#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="${ROOT}/.data"
INIT_JSON="${DATA_DIR}/init.json"
COMPOSE=(docker compose -f "${ROOT}/docker-compose.yml")
NODES=(bao1 bao2 bao3)

node_host_port() {
  case "$1" in
    bao1) echo 8200 ;;
    bao2) echo 8210 ;;
    bao3) echo 8220 ;;
    *) echo "unknown node: $1" >&2; return 1 ;;
  esac
}

node_url() {
  echo "http://127.0.0.1:$(node_host_port "$1")"
}

# Container IPv4 on the compose network. Prefer docker inspect — getent/DNS
# inside these images is unreliable on some Docker/OrbStack setups.
node_ipv4() {
  local node=$1 cid ip
  cid="$("${COMPOSE[@]}" ps -q "${node}")"
  [[ -n "${cid}" ]] || { echo "no container for ${node}" >&2; return 1; }
  ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${cid}")"
  [[ -n "${ip}" ]] || { echo "no IPv4 for ${node}" >&2; return 1; }
  echo "${ip}"
}

# Avoid curl aliases (curlie/httpie) that turn GETs into POSTs.
if [[ -z "${CURL_BIN:-}" ]]; then
  if [[ -x /usr/bin/curl ]]; then
    CURL_BIN=/usr/bin/curl
  else
    CURL_BIN="$(command -v curl)"
  fi
fi

bao_get() {
  local url=$1
  shift
  "${CURL_BIN}" -sf --max-time 5 -X GET "$@" "${url}"
}

bao_put() {
  local url=$1
  shift
  "${CURL_BIN}" -sS --max-time 30 -X PUT "$@" "${url}"
}

health_json() {
  local url
  url="$(node_url "$1")/v1/sys/health?standbyok=true&uninitcode=299&sealedcode=299"
  "${CURL_BIN}" -sS --max-time 5 -X GET -o - -w "\n%{http_code}" "${url}" 2>/dev/null || echo -e "{}\n000"
}

leader_json() {
  bao_get "$(node_url "$1")/v1/sys/leader" || echo '{}'
}

# active | standby | sealed | uninit | down
node_role() {
  local raw body code
  raw="$(health_json "$1")"
  code="$(echo "${raw}" | tail -n1)"
  body="$(echo "${raw}" | sed '$d')"
  [[ "${code}" == "000" ]] && { echo down; return; }

  # jq `//` treats false as missing — do not use `.sealed // true`.
  local sealed standby initialized
  sealed="$(echo "${body}" | jq -r 'if has("sealed") then .sealed else true end')"
  standby="$(echo "${body}" | jq -r 'if has("standby") then .standby else true end')"
  initialized="$(echo "${body}" | jq -r 'if has("initialized") then .initialized else false end')"

  if [[ "${initialized}" != "true" ]]; then
    echo uninit
  elif [[ "${sealed}" == "true" ]]; then
    echo sealed
  elif [[ "${standby}" == "true" ]]; then
    echo standby
  else
    echo active
  fi
}

find_active() {
  local node
  for node in "${NODES[@]}"; do
    if [[ "$(node_role "${node}")" == "active" ]]; then
      echo "${node}"
      return 0
    fi
  done
  return 1
}

wait_for_listeners() {
  local deadline=$((SECONDS + ${1:-120}))
  echo "waiting for API listeners..."
  while (( SECONDS < deadline )); do
    local ok=0 node
    for node in "${NODES[@]}"; do
      if "${CURL_BIN}" -sf --max-time 2 -X GET \
        "$(node_url "${node}")/v1/sys/health?standbyok=true&uninitcode=200&sealedcode=200" >/dev/null 2>&1; then
        ok=$((ok + 1))
      fi
    done
    (( ok == 3 )) && { echo "all listeners up"; return 0; }
    sleep 2
  done
  echo "timeout waiting for listeners" >&2
  return 1
}

unseal_key() {
  jq -r '.keys_base64[0] // .keys[0]' "${INIT_JSON}"
}

unseal_node() {
  local node=$1
  local role out
  role="$(node_role "${node}" 2>/dev/null || echo down)"
  if [[ "${role}" == "active" || "${role}" == "standby" ]]; then
    echo "${node}: already unsealed (${role})"
    return 0
  fi
  if [[ "${role}" == "uninit" ]]; then
    echo "${node}: uninitialized (need init, not unseal)" >&2
    return 1
  fi
  if [[ "${role}" == "down" ]]; then
    echo "${node}: down; cannot unseal" >&2
    return 1
  fi
  echo "${node}: unsealing..."
  out="$(bao_put "$(node_url "${node}")/v1/sys/unseal" \
    --header 'Content-Type: application/json' \
    --data "$(jq -nc --arg k "$(unseal_key)" '{key:$k}')")"
  if echo "${out}" | jq -e '(.errors | length) > 0' >/dev/null 2>&1; then
    echo "${node}: unseal failed: ${out}" >&2
    return 1
  fi
  # jq `//` treats false as missing — do not use `.sealed // true`.
  if [[ "$(echo "${out}" | jq -r 'if has("sealed") then .sealed else true end')" == "true" ]]; then
    echo "${node}: still sealed after unseal: ${out}" >&2
    return 1
  fi
}

clear_blackhole() {
  # Chaos may install several OUTPUT rules; flush is the reliable clear.
  local node
  for node in "${NODES[@]}"; do
    "${COMPOSE[@]}" exec -T "${node}" iptables -F OUTPUT 2>/dev/null || true
  done
  if [[ -f "${DATA_DIR}/blackhole.state" ]]; then
    echo "cleared iptables OUTPUT + ${DATA_DIR}/blackhole.state"
    rm -f "${DATA_DIR}/blackhole.state"
  fi
}

require_tools() {
  command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }
  [[ -x "${CURL_BIN}" ]] || { echo "curl required" >&2; exit 1; }
  command -v docker >/dev/null || { echo "docker required" >&2; exit 1; }
}

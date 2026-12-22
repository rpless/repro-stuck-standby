#!/usr/bin/env bash
# Seed AppRoles + ACL policies to create storage load.
# WITH_ENTITIES=1 also logs in once per role so identity entities exist
# (post-unseal loads entities, not AppRole role objects).
# Usage:
#   N=5000 ./scripts/seed-load.sh
#   N=5000 WITH_KV=1 ./scripts/seed-load.sh
#   N=5000 WITH_ENTITIES=1 ./scripts/seed-load.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

N="${N:-1000}"
WITH_KV="${WITH_KV:-0}"
WITH_ENTITIES="${WITH_ENTITIES:-0}"
START_ID="${START_ID:-1}"
ROOT_TOKEN="$(cat "${DATA_DIR}/root_token")"
ACTIVE="$(find_active)" || { echo "no active node" >&2; exit 1; }
API="$(node_url "${ACTIVE}")"
AUTH=(-H "X-Vault-Token: ${ROOT_TOKEN}" -H "Content-Type: application/json")

bao_write() {
  local path=$1 data=$2
  "${CURL_BIN}" -sf --max-time 30 -X POST "${AUTH[@]}" \
    --data "${data}" "${API}/v1/${path}" >/dev/null
}

bao_get() {
  local path=$1
  "${CURL_BIN}" -sf --max-time 30 -X GET "${AUTH[@]}" "${API}/v1/${path}"
}

# Login once to create the identity entity, then revoke the token so we do
# not leave thousands of leases. Lease Restore opens many PG connections; if
# Postgres hits max_connections, OpenBao calls Shutdown() and seals.
login_role() {
  local role=$1
  local role_id secret_id login_json client_token
  role_id="$(bao_get "auth/approle/role/${role}/role-id" | jq -r '.data.role_id')"
  secret_id="$("${CURL_BIN}" -sf --max-time 30 -X POST "${AUTH[@]}" \
    "${API}/v1/auth/approle/role/${role}/secret-id" | jq -r '.data.secret_id')"
  login_json="$("${CURL_BIN}" -sf --max-time 30 -X POST \
    -H "Content-Type: application/json" \
    --data "$(jq -nc --arg r "${role_id}" --arg s "${secret_id}" '{role_id:$r,secret_id:$s}')" \
    "${API}/v1/auth/approle/login")"
  client_token="$(echo "${login_json}" | jq -r '.auth.client_token // empty')"
  if [[ -n "${client_token}" ]]; then
    "${CURL_BIN}" -sf --max-time 30 -X POST \
      -H "X-Vault-Token: ${client_token}" \
      "${API}/v1/auth/token/revoke-self" >/dev/null || true
  fi
}

echo "==> enable engines (idempotent) on ${ACTIVE}"
"${CURL_BIN}" -sS --max-time 30 -X POST "${AUTH[@]}" \
  --data '{"type":"approle"}' "${API}/v1/sys/auth/approle" >/dev/null 2>&1 || true
"${CURL_BIN}" -sS --max-time 30 -X POST "${AUTH[@]}" \
  --data '{"type":"kv","options":{"version":"2"}}' "${API}/v1/sys/mounts/secret" >/dev/null 2>&1 || true

echo "==> seeding roles ${START_ID}..$((START_ID + N - 1)) (WITH_KV=${WITH_KV} WITH_ENTITIES=${WITH_ENTITIES})"
end=$((START_ID + N - 1))
for ((id = START_ID; id <= end; id++)); do
  role="load-role-${id}"
  policy="load-policy-${id}"
  # Minimal ACL; contents do not matter for post-unseal cost.
  policy_hcl="path \"secret/data/load/${id}/*\" { capabilities = [\"read\"] }"
  bao_write "sys/policies/acl/${policy}" \
    "$(jq -nc --arg p "${policy_hcl}" '{policy:$p}')"
  bao_write "auth/approle/role/${role}" \
    "$(jq -nc --arg p "${policy}" '{token_policies:[$p],token_ttl:"300s",token_max_ttl:"300s",token_no_default_policy:true}')"
  if [[ "${WITH_ENTITIES}" == "1" ]]; then
    login_role "${role}"
  fi
  if [[ "${WITH_KV}" == "1" ]]; then
    bao_write "secret/data/load/${id}/probe" \
      "$(jq -nc --arg v "load-${id}" '{data:{value:$v}}')"
  fi
  if (( id % 100 == 0 )) || (( id == end )); then
    echo "  seeded through role ${id}"
  fi
done

echo "==> done. Count with: ./scripts/count-load.sh"

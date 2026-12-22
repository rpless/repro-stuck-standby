#!/usr/bin/env bash
# Count AppRoles / ACL policies / top-level load KV metadata on the local cluster.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

ROOT_TOKEN="$(cat "${DATA_DIR}/root_token")"
ACTIVE="$(find_active)" || { echo "no active node" >&2; exit 1; }
API="$(node_url "${ACTIVE}")"
AUTH=(-H "X-Vault-Token: ${ROOT_TOKEN}")

list_keys() {
  local path=$1
  local body
  body="$("${CURL_BIN}" -sS --max-time 60 -X LIST "${AUTH[@]}" "${API}/v1/${path}" 2>/dev/null || echo '{}')"
  echo "${body}" | jq -r '(.data.keys // []) | length'
}

approles="$(list_keys auth/approle/role)"
policies="$(list_keys sys/policies/acl)"
entities="$(list_keys identity/entity/id)"
kv_prefixes="$("${CURL_BIN}" -sS --max-time 60 -X LIST "${AUTH[@]}" \
  "${API}/v1/secret/metadata/load" 2>/dev/null | jq -r '(.data.keys // []) | length' || echo 0)"

printf 'active_node=%s\n' "${ACTIVE}"
printf 'approle_roles=%s\n' "${approles}"
printf 'acl_policies=%s\n' "${policies}"
printf 'identity_entities=%s\n' "${entities}"
printf 'kv_prefixes=%s\n' "${kv_prefixes}"

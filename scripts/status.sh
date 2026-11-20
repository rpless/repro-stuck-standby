#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

require_tools

printf '%-8s %-10s %-8s %-40s %s\n' NODE ROLE SEALED LEADER_ADDR LEADER_CLUSTER
printf '%-8s %-10s %-8s %-40s %s\n' -------- ---------- -------- ---------------------------------------- ----------------

for node in "${NODES[@]}"; do
  raw="$(health_json "${node}")"
  code="$(echo "${raw}" | tail -n1)"
  body="$(echo "${raw}" | sed '$d')"

  if [[ "${code}" == "000" ]]; then
    printf '%-8s %-10s %-8s %-40s %s\n' "${node}" down - - -
    continue
  fi

  role="$(node_role "${node}")"
  sealed="$(echo "${body}" | jq -r 'if has("sealed") then .sealed else true end')"
  leader="$(leader_json "${node}")"
  laddr="$(echo "${leader}" | jq -r '.leader_address // empty')"
  lcaddr="$(echo "${leader}" | jq -r '.leader_cluster_address // empty')"

  mark=""
  if [[ "${role}" == "standby" && -z "${lcaddr}" ]]; then
    mark="  <-- empty-leader"
  fi

  printf '%-8s %-10s %-8s %-40s %s%s\n' \
    "${node}" "${role}" "${sealed}" "${laddr:--}" "${lcaddr:--}${mark}"
done

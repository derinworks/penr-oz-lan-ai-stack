#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

while IFS=':' read -r P_USER P_PORT P_KEY; do
  [[ -z "${P_USER}" ]] && continue
  MODEL_NAME=$(curl -sf -H "Authorization: Bearer ${P_KEY}" "http://127.0.0.1:${P_PORT}/v1/models" | python3 -c "import sys, json; data=json.load(sys.stdin).get('data', []); print(data[0]['id'] if data else 'default')")
  REPLY=$(curl -sf "http://127.0.0.1:${P_PORT}/v1/chat/completions" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${P_KEY}" \
    -d "{\"model\":\"${MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with only: OK\"}],\"max_tokens\":256}" \
    | python3 -c "import sys, json; print(json.load(sys.stdin)['choices'][0]['message']['content'].strip())")
  printf "%-12s (127.0.0.1:%s) -> %s\n" "${P_USER}" "${P_PORT}" "${REPLY}"
done < <(sudo cat "${USERS_REGISTRY}")

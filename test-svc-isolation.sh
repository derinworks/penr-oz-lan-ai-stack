#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

for u in "${OLLAMA_USER}" "${HERMES_USER}" "${WEBUI_USER}"; do
  echo "=== User: $u ==="
  os_user_info "$u"
  sudo -l -U "$u" 2>&1 | sed 's/^/  Sudo:  /'
done

echo "=== Cross-Access & Secret Isolation Check ==="
OLLAMA_HOME_DIR="$(os_user_home "${OLLAMA_USER}")"
for actor in "${OLLAMA_USER}" "${HERMES_USER}" "${WEBUI_USER}"; do
  for target in "${OLLAMA_HOME_DIR}" "${HERMES_HOME}" "${WEBUI_HOME}" "${USERS_REGISTRY}" "${WEBUI_ENV_FILE}"; do
    [[ "${actor}" == "${OLLAMA_USER}" && "${target}" == "${OLLAMA_HOME_DIR}" ]] && continue
    [[ "${actor}" == "${HERMES_USER}" && "${target}" == "${HERMES_HOME}" ]] && continue
    [[ "${actor}" == "${WEBUI_USER}" && ( "${target}" == "${WEBUI_HOME}" || "${target}" == "${WEBUI_ENV_FILE}" ) ]] && continue

    if sudo -u "${actor}" test -r "${target}" 2>/dev/null; then
      echo "  [WARN] ${actor} CAN read ${target}"
    else
      echo "  [OK]   ${actor} blocked from ${target}"
    fi
  done
done

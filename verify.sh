#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

MODE=$(sudo_get_env_val "${STACK_CONF}" "EXPOSURE_MODE")

if [[ "${MODE}" == "localhost" ]]; then
  FAIL=0
  # Ollama, Open WebUI and every Hermes profile must listen on loopback only
  for port in 11434 "${WEBUI_INTERNAL_PORT}" $(sudo cut -d: -f2 "${USERS_REGISTRY}"); do
    ADDRS="$(os_port_listeners "${port}")"
    if [[ -z "${ADDRS}" ]]; then
      echo "FAIL: nothing listening on port ${port}"
      FAIL=1
    elif grep -qvE '^(127\.0\.0\.1|\[::1\]):' <<<"${ADDRS}"; then
      echo "FAIL: port ${port} is exposed:" ${ADDRS}
      FAIL=1
    else
      echo "OK: port ${port} is loopback only"
    fi
  done
  while IFS= read -r cfg_path; do
    [[ -z "${cfg_path}" ]] && continue
    if sudo test -e "${cfg_path}"; then
      echo "FAIL: LAN proxy config still present: ${cfg_path}"
      FAIL=1
    fi
  done < <(os_lan_nginx_config_paths)
  # Not opened by this stack in localhost mode, but worth knowing about
  os_list_web_port_notes
  exit "${FAIL}"
fi

LAN_IP=$(sudo_get_env_val "${STACK_CONF}" "LAN_IP")
os_list_stack_ports
sudo -u "${WEBUI_USER}" test -r "${TLS_KEY}" || echo "OK: ${WEBUI_USER} cannot read TLS private key"
curl -kIL "http://${LAN_IP}" | grep -E 'HTTP/|Location:'
os_list_web_ports

#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Idempotent Multi-User LAN AI Stack Orchestrator (Linux & macOS)
# Stack: Ollama (127.0.0.1:11434, user: ollama)
#     -> Hermes Profiles (127.0.0.1:8642+, user: hermes-svc)
#     -> Open WebUI HTTP (127.0.0.1:8080, user: openwebui-svc, zero capabilities)
#     -> Nginx HTTPS Reverse Proxy (LAN:443 + LAN:80 redirect, self-signed SAN TLS)
# Exposure: 'lan' (default) or 'localhost' (loopback only: no Nginx, no web ports opened)
# Power: Activity-aware idle auto-suspend + pre-sleep VRAM unload
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

require_non_root_admin

CLEAN_MODE=""
EXPOSURE_ARG=""
for arg in "$@"; do
  case "${arg}" in
    --clean) CLEAN_MODE="2" ;;
    --reset) CLEAN_MODE="3" ;;
    --localhost) EXPOSURE_ARG="localhost" ;;
    --lan) EXPOSURE_ARG="lan" ;;
    *)
      echo "Usage: $0 [--clean|--reset] [--localhost|--lan]" >&2
      exit 1
      ;;
  esac
done

# ------------------------------------------------------------------------------
# Step 1: Pre-Deploy Cleanup & Interactive Configuration
# ------------------------------------------------------------------------------
echo "=============================================================================="
echo " Multi-User Local AI Stack Setup (${STACK_OS} / ${SERVICE_MGR_NAME})"
echo " (Ollama + Hermes + Open WebUI + Nginx HTTPS)"
echo "=============================================================================="

if [[ -z "${CLEAN_MODE}" ]]; then
  echo ""
  echo "Pre-Deploy Cleanup Mode:"
  echo "  1) None                (Default: Keep running services if unchanged)"
  echo "  2) Clean Runtime State (Stop services, clear stale PIDs, reset failed units)"
  echo "  3) Full State Reset    (Wipe stack config, TLS certs, Nginx site & units; keep venvs/models)"
  read -rp "Choice [default: 1]: " INPUT_CLEAN
  CLEAN_MODE="${INPUT_CLEAN:-1}"
fi

# Remember any previous LAN binding before --reset can wipe it (needed to revoke firewall rules)
PREV_LAN_IP=$(sudo_get_env_val "${STACK_CONF}" "LAN_IP")
PREV_LAN_IFACE=$(sudo_get_env_val "${STACK_CONF}" "LAN_IFACE")
PREV_LAN_SUBNET=$(sudo_get_env_val "${STACK_CONF}" "LAN_SUBNET")

if [[ "${CLEAN_MODE}" == "2" ]]; then
  os_cleanup_runtime
elif [[ "${CLEAN_MODE}" == "3" ]]; then
  os_cleanup_full_reset
fi

# Provision isolated non-sudo service users before reading/writing state
os_ensure_service_user "${HERMES_USER}" "${HERMES_HOME}"
os_ensure_service_user "${WEBUI_USER}" "${WEBUI_HOME}"
ensure_state_dirs

os_detect_network_defaults

SAVED_MODEL_CHOICE=$(sudo_get_env_val "${STACK_CONF}" "MODEL_CHOICE")
SAVED_CUSTOM_MODEL=$(sudo_get_env_val "${STACK_CONF}" "CUSTOM_MODEL")
SAVED_LAN_IP=$(sudo_get_env_val "${STACK_CONF}" "LAN_IP")
SAVED_LAN_IFACE=$(sudo_get_env_val "${STACK_CONF}" "LAN_IFACE")
SAVED_LAN_SUBNET=$(sudo_get_env_val "${STACK_CONF}" "LAN_SUBNET")
SAVED_SANDBOX_MODE=$(sudo_get_env_val "${STACK_CONF}" "SANDBOX_MODE")
SAVED_IDLE_MINS=$(sudo_get_env_val "${STACK_CONF}" "IDLE_SUSPEND_MINS")
SAVED_EXPOSURE_MODE=$(sudo_get_env_val "${STACK_CONF}" "EXPOSURE_MODE")

echo ""
echo "Select Ollama Gemma 4 Model:"
echo "  1) gemma4:12b  (Fastest: ~9GB VRAM/RAM, up to 3 parallel slots @ 32K ctx)"
echo "  2) gemma4:26b  (MoE 26B A4B: ~17GB total, full GPU on 32GB Mac or GPU+RAM split on 16GB GPU)"
echo "  3) Custom      (Specify any Ollama tag, e.g., gemma4:31b)"
read -rp "Choice [default: ${SAVED_MODEL_CHOICE:-1}]: " INPUT_MODEL
MODEL_CHOICE="${INPUT_MODEL:-${SAVED_MODEL_CHOICE:-1}}"

CUSTOM_MODEL="${SAVED_CUSTOM_MODEL:-gemma4:12b}"
if [[ "${MODEL_CHOICE}" == "3" ]]; then
  read -rp "Enter exact Ollama model tag [default: ${CUSTOM_MODEL}]: " INPUT_CUSTOM_MODEL
  CUSTOM_MODEL="${INPUT_CUSTOM_MODEL:-${CUSTOM_MODEL}}"
  OLLAMA_MODEL="${CUSTOM_MODEL}"
elif [[ "${MODEL_CHOICE}" == "2" ]]; then
  OLLAMA_MODEL="gemma4:26b"
else
  OLLAMA_MODEL="gemma4:12b"
fi

if [[ -n "${EXPOSURE_ARG}" ]]; then
  EXPOSURE_MODE="${EXPOSURE_ARG}"
else
  DEFAULT_EXPOSURE_CHOICE=1
  [[ "${SAVED_EXPOSURE_MODE}" == "localhost" ]] && DEFAULT_EXPOSURE_CHOICE=2
  echo ""
  echo "Select Network Exposure:"
  echo "  1) LAN        (Nginx HTTPS on the LAN IP; reachable from other devices)"
  echo "  2) Localhost  (Loopback only: http://127.0.0.1:${WEBUI_INTERNAL_PORT}; no Nginx, no web ports opened)"
  read -rp "Choice [default: ${DEFAULT_EXPOSURE_CHOICE}]: " INPUT_EXPOSURE
  case "${INPUT_EXPOSURE:-${DEFAULT_EXPOSURE_CHOICE}}" in
    1) EXPOSURE_MODE="lan" ;;
    2) EXPOSURE_MODE="localhost" ;;
    *) echo "Error: choose 1 or 2." >&2; exit 1 ;;
  esac
fi

LAN_IFACE="${SAVED_LAN_IFACE:-${DEFAULT_IFACE}}"
LAN_IP="${SAVED_LAN_IP:-${DEFAULT_LAN_IP}}"
LAN_SUBNET="${SAVED_LAN_SUBNET:-${DEFAULT_SUBNET}}"

if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  echo ""
  read -rp "LAN Interface [default: ${LAN_IFACE}]: " INPUT_IFACE
  LAN_IFACE="${INPUT_IFACE:-${LAN_IFACE}}"

  read -rp "${LAN_IP_PROMPT} [default: ${LAN_IP}]: " INPUT_IP
  LAN_IP="${INPUT_IP:-${LAN_IP}}"

  read -rp "${LAN_SUBNET_PROMPT} [default: ${LAN_SUBNET}]: " INPUT_SUBNET
  LAN_SUBNET="${INPUT_SUBNET:-${LAN_SUBNET}}"
fi

echo ""
echo "Select Agent Tool Execution Policy for LAN Users:"
echo "  1) Safe Chat, Web Search & RAG Only (Disables host shell/code execution - 0% host risk)"
echo "  2) Air-Gapped Docker Code Sandbox   (Allows Python/bash inside network=none container)"
read -rp "Choice [default: ${SAVED_SANDBOX_MODE:-1}]: " INPUT_SANDBOX
SANDBOX_MODE="${INPUT_SANDBOX:-${SAVED_SANDBOX_MODE:-1}}"

echo ""
read -rp "Total idle minutes before auto-suspend (0 = disable, 60 = 30m VRAM keep + 30m idle) [default: ${SAVED_IDLE_MINS:-60}]: " INPUT_IDLE
IDLE_SUSPEND_MINS="${INPUT_IDLE:-${SAVED_IDLE_MINS:-60}}"
IDLE_SUSPEND_MINS=$(printf '%s' "${IDLE_SUSPEND_MINS}" | tr -dc '0-9')
[[ -z "${IDLE_SUSPEND_MINS}" ]] && IDLE_SUSPEND_MINS=60

echo ""
if sudo test -s "${USERS_REGISTRY}"; then
  echo "Currently registered Hermes profiles:"
  sudo awk -F':' '{printf "  - %s (127.0.0.1:%s)\n", $1, $2}' "${USERS_REGISTRY}"
fi
read -rp "Enter space-separated usernames to ensure exist (e.g., alice bob) [press Enter to keep current]: " INPUT_USERS

if [[ -z "${INPUT_USERS}" ]] && ! sudo test -s "${USERS_REGISTRY}"; then
  INPUT_USERS="user1"
  echo "No existing users found; defaulting to '${INPUT_USERS}'."
fi

echo ""
read -rp "${HOST_SETUP_PROMPT}" RUN_HOST_SETUP
RUN_HOST_SETUP="${RUN_HOST_SETUP:-N}"

# Persist choices
sudo_upsert_env "${STACK_CONF}" "MODEL_CHOICE" "${MODEL_CHOICE}"
sudo_upsert_env "${STACK_CONF}" "CUSTOM_MODEL" "${CUSTOM_MODEL}"
sudo_upsert_env "${STACK_CONF}" "EXPOSURE_MODE" "${EXPOSURE_MODE}"
if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  sudo_upsert_env "${STACK_CONF}" "LAN_IFACE" "${LAN_IFACE}"
  sudo_upsert_env "${STACK_CONF}" "LAN_IP" "${LAN_IP}"
  sudo_upsert_env "${STACK_CONF}" "LAN_SUBNET" "${LAN_SUBNET}"
fi
sudo_upsert_env "${STACK_CONF}" "SANDBOX_MODE" "${SANDBOX_MODE}"
sudo_upsert_env "${STACK_CONF}" "IDLE_SUSPEND_MINS" "${IDLE_SUSPEND_MINS}"

# Register any newly specified users now so USER_COUNT drives Ollama parallel/context sizing
register_users "${INPUT_USERS}"

# Close LAN exposure first, so a failure later in the run cannot leave it open
if [[ "${EXPOSURE_MODE}" == "localhost" ]]; then
  os_close_lan_exposure "${PREV_LAN_IFACE}" "${PREV_LAN_IP}" "${PREV_LAN_SUBNET}"
fi

# ------------------------------------------------------------------------------
# Step 2: Host Prerequisites, Nginx Package & Firewall
# ------------------------------------------------------------------------------
os_install_host_prereqs_and_firewall \
  "${RUN_HOST_SETUP}" "${EXPOSURE_MODE}" "${SANDBOX_MODE}" \
  "${LAN_IFACE}" "${LAN_IP}" "${LAN_SUBNET}"

# ------------------------------------------------------------------------------
# Step 3: Install & Tune Ollama Under Dedicated 'ollama' User (127.0.0.1:11434)
# ------------------------------------------------------------------------------
os_compute_ollama_budget "${MODEL_CHOICE}" "${USER_COUNT}"
os_install_and_configure_ollama "${OLLAMA_MODEL}" "${OLLAMA_NUM_PARALLEL}" "${OLLAMA_CONTEXT_LENGTH}"

# ------------------------------------------------------------------------------
# Step 4: Install uv, Hermes Agent (hermes-svc), and Open WebUI (openwebui-svc)
# ------------------------------------------------------------------------------
install_uv_and_python_stacks
os_configure_docker_access_for_hermes "${SANDBOX_MODE}"

# ------------------------------------------------------------------------------
# Step 5: Provision Per-User Isolated Hermes Profiles & Service Units
# ------------------------------------------------------------------------------
echo "==> [4/7] Configuring isolated Hermes profiles under '${HERMES_USER}'..."
os_setup_hermes_service_template "${SANDBOX_MODE}"

BASE_URLS_LIST=()
API_KEYS_LIST=()

while IFS=':' read -r P_USER P_PORT P_KEY; do
  [[ -z "${P_USER}" ]] && continue
  configure_hermes_profile_common "${P_USER}" "${P_PORT}" "${P_KEY}" "${OLLAMA_MODEL}" "${SANDBOX_MODE}"
  os_start_hermes_profile "${P_USER}"

  BASE_URLS_LIST+=("http://127.0.0.1:${P_PORT}/v1")
  API_KEYS_LIST+=("${P_KEY}")
done < <(sudo cat "${USERS_REGISTRY}")

# ------------------------------------------------------------------------------
# Step 6: Start Loopback Open WebUI (127.0.0.1:8080) & Optional Nginx HTTPS Proxy
# ------------------------------------------------------------------------------
JOINED_URLS=$(IFS=';'; echo "${BASE_URLS_LIST[*]}")
JOINED_KEYS=$(IFS=';'; echo "${API_KEYS_LIST[*]}")

configure_webui_env_common "${EXPOSURE_MODE}" "${LAN_IP}" "${JOINED_URLS}" "${JOINED_KEYS}"
os_setup_webui_service "${WEBUI_VENV}" "${WEBUI_DATA_DIR}"

if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  HOST_SHORT=$(hostname -s 2>/dev/null || echo "localhost")
  ensure_tls_san_cert "${LAN_IP}" "${HOST_SHORT}"
  os_deploy_nginx_lan "${LAN_IP}" "${HOST_SHORT}"
fi

# ------------------------------------------------------------------------------
# Step 7: Configure Pre-Sleep VRAM Eviction & Activity-Aware Idle Auto-Suspend
# ------------------------------------------------------------------------------
os_configure_power_management "${IDLE_SUSPEND_MINS}"

# ------------------------------------------------------------------------------
# Step 8: Wait for Readiness & Output Status Map
# ------------------------------------------------------------------------------
verify_hermes_profiles_and_print_summary

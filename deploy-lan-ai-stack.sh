#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Idempotent Multi-User LAN AI Stack Orchestrator (Admin Context -> Non-Sudo Users)
# Stack: Ollama (127.0.0.1:11434, user: ollama)
#     -> Hermes Profiles (127.0.0.1:8642+, user: hermes-svc)
#     -> Open WebUI HTTP (127.0.0.1:8080, user: openwebui-svc, zero capabilities)
#     -> Nginx HTTPS Reverse Proxy (LAN:443 + LAN:80 redirect, self-signed SAN TLS)
# Exposure: 'lan' (default) or 'localhost' (loopback only: no Nginx, no web ports opened)
# Power: Activity-aware idle auto-suspend + pre-sleep VRAM unload
# ==============================================================================

if [[ "${EUID}" -eq 0 ]]; then
  echo "Error: Run this script as your standard sudo-capable admin user (not directly as root)."
  exit 1
fi

echo "==> Validating admin sudo privileges..."
sudo -v

# Dedicated non-sudo service accounts & internal ports
OLLAMA_USER="ollama"
HERMES_USER="hermes-svc"
HERMES_HOME="/var/lib/hermes-svc"
WEBUI_USER="openwebui-svc"
WEBUI_HOME="/var/lib/openwebui-svc"
WEBUI_INTERNAL_PORT="8080"

# Root-managed state, TLS & Nginx paths
STATE_DIR="/etc/lan-ai-stack"
TLS_DIR="${STATE_DIR}/tls"
TLS_CERT="${TLS_DIR}/webui.crt"
TLS_KEY="${TLS_DIR}/webui.key"
NGINX_SITE_AVAIL="/etc/nginx/sites-available/lan-ai-stack.conf"
NGINX_SITE_ENABLED="/etc/nginx/sites-enabled/lan-ai-stack.conf"
NGINX_CONFD_FILE="/etc/nginx/conf.d/lan-ai-stack.conf"
SYSTEMD_SYS_DIR="/etc/systemd/system"
USERS_REGISTRY="${STATE_DIR}/users.registry"
STACK_CONF="${STATE_DIR}/stack.conf"
WEBUI_ENV_FILE="${STATE_DIR}/webui.env"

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
# Helper Functions (Idempotent Root-Privileged File & Service Operations)
# ------------------------------------------------------------------------------
sudo_upsert_env() {
  local file="$1" key="$2" val="$3" owner="${4:-root:root}" mode="${5:-0600}"
  sudo mkdir -p "$(dirname "$file")"
  sudo touch "$file"
  if sudo grep -qE "^${key}=" "$file" 2>/dev/null; then
    sudo grep -vE "^${key}=" "$file" | sudo tee "${file}.tmp" >/dev/null || true
    printf '%s=%s\n' "$key" "$val" | sudo tee -a "${file}.tmp" >/dev/null
    sudo mv "${file}.tmp" "$file"
  else
    printf '%s=%s\n' "$key" "$val" | sudo tee -a "$file" >/dev/null
  fi
  sudo chown "$owner" "$file"
  sudo chmod "$mode" "$file"
}

sudo_get_env_val() {
  local file="$1" key="$2"
  if sudo test -f "$file" && sudo grep -qE "^${key}=" "$file"; then
    sudo grep -E "^${key}=" "$file" | tail -n1 | cut -d'=' -f2-
  else
    echo ""
  fi
}

sudo_write_unit_if_changed() {
  local unit_path="$1" content="$2"
  local tmp_file="${unit_path}.tmp"
  sudo mkdir -p "$(dirname "$unit_path")"
  printf '%s\n' "$content" | sudo tee "$tmp_file" >/dev/null
  if ! sudo test -f "$unit_path" || ! sudo cmp -s "$tmp_file" "$unit_path"; then
    sudo mv "$tmp_file" "$unit_path"
    sudo chmod 0644 "$unit_path"
    return 0 # Changed
  else
    sudo rm -f "$tmp_file"
    return 1 # Unchanged
  fi
}

ensure_service_user() {
  local svc_user="$1" svc_home="$2"
  if ! id -u "${svc_user}" >/dev/null 2>&1; then
    sudo useradd --system --create-home --home-dir "${svc_home}" --shell /usr/sbin/nologin --user-group "${svc_user}"
  fi
  sudo mkdir -p "${svc_home}"
  sudo chown -R "${svc_user}:${svc_user}" "${svc_home}"
  sudo chmod 0750 "${svc_home}"
}

# ------------------------------------------------------------------------------
# Step 1: Pre-Deploy Cleanup & Interactive Configuration
# ------------------------------------------------------------------------------
echo "=============================================================================="
echo " Multi-User Local AI Stack Setup (Ollama + Hermes + Open WebUI + Nginx HTTPS)"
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

# Remember any previous LAN binding before --reset can wipe it (needed to revoke UFW rules)
PREV_LAN_IP=$(sudo_get_env_val "${STACK_CONF}" "LAN_IP")
PREV_LAN_IFACE=$(sudo_get_env_val "${STACK_CONF}" "LAN_IFACE")
PREV_LAN_SUBNET=$(sudo_get_env_val "${STACK_CONF}" "LAN_SUBNET")

if [[ "${CLEAN_MODE}" == "2" ]]; then
  echo "==> Cleaning runtime state (stopping services, clearing PIDs, resetting failed units)..."
  sudo systemctl stop nginx open-webui.service 'hermes-profile@*.service' ollama.service lan-ai-idle-suspend.timer 2>/dev/null || true
  sudo rm -f "${HERMES_HOME}"/.hermes/profiles/*/gateway.pid /run/lan-ai-idle.stamp
  sudo systemctl reset-failed
elif [[ "${CLEAN_MODE}" == "3" ]]; then
  echo "==> Performing full state reset (preserving venvs and downloaded Ollama models)..."
  sudo systemctl stop nginx open-webui.service 'hermes-profile@*.service' ollama.service lan-ai-idle-suspend.timer 2>/dev/null || true
  sudo systemctl disable open-webui.service ollama.service lan-ai-stack-sleep.service lan-ai-idle-suspend.timer 2>/dev/null || true
  sudo rm -f "${SYSTEMD_SYS_DIR}/open-webui.service" \
             "${SYSTEMD_SYS_DIR}/hermes-profile@.service" \
             "${SYSTEMD_SYS_DIR}/multi-user.target.wants/hermes-profile@"*.service \
             "${SYSTEMD_SYS_DIR}/ollama.service.d/override.conf" \
             "${SYSTEMD_SYS_DIR}/lan-ai-stack-sleep.service" \
             "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.service" \
             "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.timer" \
             "/usr/local/sbin/lan-ai-idle-check.sh" \
             "/lib/systemd/system-sleep/lan-ai-idle-reset" \
             "/etc/dconf/db/gdm.d/01-no-suspend" \
             "${NGINX_SITE_ENABLED}" \
             "${NGINX_SITE_AVAIL}" \
             "${NGINX_CONFD_FILE}"
  sudo rm -rf "${STATE_DIR}" "${HERMES_HOME}/.hermes/profiles"
  command -v dconf >/dev/null 2>&1 && sudo dconf update || true
  sudo systemctl daemon-reload
  sudo systemctl reset-failed
fi

# Provision isolated non-sudo service users before reading/writing state
ensure_service_user "${HERMES_USER}" "${HERMES_HOME}"
ensure_service_user "${WEBUI_USER}" "${WEBUI_HOME}"

sudo mkdir -p "${STATE_DIR}"
sudo chown "root:${WEBUI_USER}" "${STATE_DIR}"
sudo chmod 0750 "${STATE_DIR}"

# TLS private key directory is locked strictly to root for Nginx master process
sudo mkdir -p "${TLS_DIR}"
sudo chown root:root "${TLS_DIR}"
sudo chmod 0700 "${TLS_DIR}"

if ! sudo test -f "${USERS_REGISTRY}"; then
  sudo touch "${USERS_REGISTRY}"
fi
sudo chown root:root "${USERS_REGISTRY}"
sudo chmod 0600 "${USERS_REGISTRY}"

DEFAULT_IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)
if [[ -z "${DEFAULT_IFACE}" ]]; then
  DEFAULT_IFACE=$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" {print $2; exit}')
fi
DEFAULT_LAN_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
DEFAULT_SUBNET=$(ip -o -f inet addr show dev "${DEFAULT_IFACE:-eth0}" 2>/dev/null | awk '{print $4}' | head -n1)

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
echo "  1) gemma4:12b  (Fastest: ~9GB VRAM, 100% GPU, up to 3 parallel slots @ 32K ctx)"
echo "  2) gemma4:26b  (MoE 26B A4B: ~17GB total, auto GPU+RAM layer split, deeper reasoning)"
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

  read -rp "Ubuntu LAN IP for Nginx HTTPS reverse proxy [default: ${LAN_IP}]: " INPUT_IP
  LAN_IP="${INPUT_IP:-${LAN_IP}}"

  read -rp "LAN Subnet CIDR for UFW firewall [default: ${LAN_SUBNET}]: " INPUT_SUBNET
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
IDLE_SUSPEND_MINS=$(echo "${IDLE_SUSPEND_MINS}" | tr -dc '0-9')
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
read -rp "Configure host apt prerequisites and UFW firewall rules? (y/N): " RUN_HOST_SETUP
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
for RAW_USER in ${INPUT_USERS}; do
  CLEAN_USER=$(echo "${RAW_USER}" | tr -cd '[:alnum:]_-' | tr '[:upper:]' '[:lower:]')
  [[ -z "${CLEAN_USER}" ]] && continue
  if ! sudo grep -qE "^${CLEAN_USER}:" "${USERS_REGISTRY}"; then
    LAST_PORT=$(sudo awk -F':' 'BEGIN{max=8641} $2>max{max=$2} END{print max}' "${USERS_REGISTRY}")
    NEXT_PORT=$((LAST_PORT + 1))
    NEW_KEY=$(openssl rand -hex 32)
    echo "${CLEAN_USER}:${NEXT_PORT}:${NEW_KEY}" | sudo tee -a "${USERS_REGISTRY}" >/dev/null
  fi
done
sudo chmod 0600 "${USERS_REGISTRY}"

USER_COUNT=$(sudo grep -cve '^\s*$' "${USERS_REGISTRY}" || echo 1)
[[ "${USER_COUNT}" -lt 1 ]] && USER_COUNT=1

# Close LAN exposure first, so a failure later in the run cannot leave it open
if [[ "${EXPOSURE_MODE}" == "localhost" ]]; then
  echo "==> Localhost mode: removing LAN-facing Nginx site and web firewall rules..."
  sudo rm -f "${NGINX_SITE_ENABLED}" "${NGINX_SITE_AVAIL}" "${NGINX_CONFD_FILE}"
  if systemctl is-active --quiet nginx 2>/dev/null; then
    # restart (not reload) so established LAN connections are dropped too
    sudo systemctl restart nginx || sudo systemctl stop nginx
  fi
  if command -v ufw >/dev/null 2>&1 && [[ -n "${PREV_LAN_IFACE}" && -n "${PREV_LAN_IP}" && -n "${PREV_LAN_SUBNET}" ]]; then
    for port in 443 80; do
      sudo ufw delete allow in on "${PREV_LAN_IFACE}" from "${PREV_LAN_SUBNET}" to "${PREV_LAN_IP}" port "${port}" proto tcp || true
    done
  fi
fi

# ------------------------------------------------------------------------------
# Step 2: Host Prerequisites, Nginx Package & UFW Firewall
# ------------------------------------------------------------------------------
if [[ "${RUN_HOST_SETUP}" =~ ^[Yy]$ ]]; then
  echo "==> [1/7] Installing host prerequisites, Nginx, and configuring UFW firewall..."
  sudo apt-get update -qq
  HOST_PKGS=(curl git tar xz-utils python3-dev build-essential openssl ufw zstd)
  [[ "${EXPOSURE_MODE}" == "lan" ]] && HOST_PKGS+=(nginx)
  sudo apt-get install -y -qq "${HOST_PKGS[@]}"

  sudo ufw default deny incoming
  sudo ufw default allow outgoing
  if [[ -n "${LAN_SUBNET}" ]]; then
    # SSH is host administration, not part of the stack: keep it so nobody is locked out
    sudo ufw allow from "${LAN_SUBNET}" to any port 22 proto tcp
    if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
      sudo ufw allow in on "${LAN_IFACE}" from "${LAN_SUBNET}" to "${LAN_IP}" port 443 proto tcp
      sudo ufw allow in on "${LAN_IFACE}" from "${LAN_SUBNET}" to "${LAN_IP}" port 80 proto tcp
      sudo ufw delete allow in on "${LAN_IFACE}" from "${LAN_SUBNET}" to "${LAN_IP}" port 3000 proto tcp 2>/dev/null || true
    fi
  fi
  sudo ufw --force enable
else
  echo "==> [1/7] Skipping full apt/UFW setup (ensuring required packages are installed)..."
  if [[ "${EXPOSURE_MODE}" == "lan" ]] && ! command -v nginx >/dev/null 2>&1; then
    sudo apt-get update -qq && sudo apt-get install -y -qq nginx
  fi
fi

# Ensure Docker Engine is available when Option 2 (Air-Gapped Docker Sandbox) is selected
if [[ "${SANDBOX_MODE}" == "2" ]]; then
  if ! command -v docker >/dev/null 2>&1; then
    echo "==> Installing docker.io for Hermes air-gapped code sandbox..."
    sudo apt-get update -qq && sudo apt-get install -y -qq docker.io
  fi
  sudo systemctl enable --now docker
fi

# ------------------------------------------------------------------------------
# Step 3: Install & Tune Ollama Under Dedicated 'ollama' User (127.0.0.1:11434)
# ------------------------------------------------------------------------------
echo "==> [2/7] Installing and tuning Ollama for ${OLLAMA_MODEL} (${USER_COUNT} user(s))..."
if ! command -v ollama >/dev/null 2>&1; then
  curl -fsSL https://ollama.com/install.sh | sh
fi

# Compute VRAM-safe concurrency & context budget for 16 GB GPU + 32 GB RAM
if [[ "${MODEL_CHOICE}" == "2" ]]; then
  if [[ "${USER_COUNT}" -le 1 ]]; then
    OLLAMA_NUM_PARALLEL=1
    OLLAMA_CONTEXT_LENGTH=16384
  else
    OLLAMA_NUM_PARALLEL=2
    OLLAMA_CONTEXT_LENGTH=8192
  fi
elif [[ "${MODEL_CHOICE}" == "3" ]]; then
  OLLAMA_NUM_PARALLEL=$(( USER_COUNT > 2 ? 2 : USER_COUNT ))
  OLLAMA_CONTEXT_LENGTH=16384
else
  if [[ "${USER_COUNT}" -le 1 ]]; then
    OLLAMA_NUM_PARALLEL=1
    OLLAMA_CONTEXT_LENGTH=32768
  elif [[ "${USER_COUNT}" -eq 2 ]]; then
    OLLAMA_NUM_PARALLEL=2
    OLLAMA_CONTEXT_LENGTH=32768
  else
    OLLAMA_NUM_PARALLEL=3
    OLLAMA_CONTEXT_LENGTH=16384
  fi
fi

OLLAMA_OVERRIDE_CONTENT="[Service]
Environment=\"OLLAMA_HOST=127.0.0.1:11434\"
Environment=\"OLLAMA_FLASH_ATTENTION=1\"
Environment=\"OLLAMA_KV_CACHE_TYPE=q8_0\"
Environment=\"OLLAMA_MAX_LOADED_MODELS=1\"
Environment=\"OLLAMA_KEEP_ALIVE=30m\"
Environment=\"OLLAMA_NUM_PARALLEL=${OLLAMA_NUM_PARALLEL}\"
Environment=\"OLLAMA_CONTEXT_LENGTH=${OLLAMA_CONTEXT_LENGTH}\""

if sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/ollama.service.d/override.conf" "${OLLAMA_OVERRIDE_CONTENT}"; then
  sudo systemctl daemon-reload
  sudo systemctl enable ollama.service
  sudo systemctl restart ollama.service
else
  sudo systemctl enable --now ollama.service
fi

echo "==> Waiting for Ollama API on 127.0.0.1:11434..."
OLLAMA_READY=0
for ((i=0; i<30; i++)); do
  if curl -sf -o /dev/null http://127.0.0.1:11434/api/tags; then
    OLLAMA_READY=1
    break
  fi
  sleep 1
done

if [[ "${OLLAMA_READY}" -ne 1 ]]; then
  echo "Error: ollama.service failed to listen on 127.0.0.1:11434."
  sudo journalctl -u ollama.service -n 25 --no-pager
  exit 1
fi

echo "==> Ensuring Ollama model '${OLLAMA_MODEL}' is pulled (parallel=${OLLAMA_NUM_PARALLEL}, ctx=${OLLAMA_CONTEXT_LENGTH})..."
sudo -u "${OLLAMA_USER}" -H env -C /tmp ollama pull "${OLLAMA_MODEL}"

# ------------------------------------------------------------------------------
# Step 4: Install uv, Hermes Agent (hermes-svc), and Open WebUI (openwebui-svc)
# ------------------------------------------------------------------------------
echo "==> [3/7] Installing uv, Hermes Agent (${HERMES_USER}), and Open WebUI (${WEBUI_USER})..."
rm -f "${HOME}/.local/bin/uv" "${HOME}/.local/bin/uvx"

if [[ ! -x "/usr/local/bin/uv" ]]; then
  curl -LsSf https://astral.sh/uv/install.sh | sudo env UV_INSTALL_DIR="/usr/local/bin" UV_NO_MODIFY_PATH=1 sh
fi

# Provision helper venv with PyYAML inside hermes-svc home
HERMES_TOOLS_VENV="${HERMES_HOME}/.venvs/tools"
if ! sudo test -x "${HERMES_TOOLS_VENV}/bin/python"; then
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" /usr/local/bin/uv --no-config venv "${HERMES_TOOLS_VENV}" --python 3.12
fi
sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" /usr/local/bin/uv --no-config pip install --python "${HERMES_TOOLS_VENV}/bin/python" pyyaml

# Install Hermes Agent strictly inside non-sudo hermes-svc home
if ! sudo test -x "${HERMES_HOME}/.local/bin/hermes"; then
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" PATH="/usr/local/bin:/usr/bin:/bin" bash -c 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive'
fi

# Install Open WebUI strictly inside non-sudo openwebui-svc home
WEBUI_VENV="${WEBUI_HOME}/.venvs/open-webui"
if ! sudo test -x "${WEBUI_VENV}/bin/python"; then
  sudo -u "${WEBUI_USER}" -H env -C "${WEBUI_HOME}" /usr/local/bin/uv --no-config venv "${WEBUI_VENV}" --python 3.12
fi
sudo -u "${WEBUI_USER}" -H env -C "${WEBUI_HOME}" /usr/local/bin/uv --no-config pip install --python "${WEBUI_VENV}/bin/python" open-webui

if [[ "${SANDBOX_MODE}" == "2" ]] && getent group docker >/dev/null 2>&1; then
  sudo usermod -aG docker "${HERMES_USER}"
fi

# ------------------------------------------------------------------------------
# Step 5: Provision Per-User Isolated Hermes Profiles & Systemd Template Unit
# ------------------------------------------------------------------------------
echo "==> [4/7] Configuring isolated Hermes profiles under '${HERMES_USER}'..."

DOCKER_RW_PATH=""
if [[ "${SANDBOX_MODE}" == "2" ]]; then
  DOCKER_RW_PATH=" -/var/run/docker.sock"
fi

HERMES_TEMPLATE_CONTENT="[Unit]
Description=Hermes Agent Isolated Profile (%i)
After=network-online.target ollama.service
Wants=ollama.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${HERMES_USER}
Group=${HERMES_USER}
WorkingDirectory=${HERMES_HOME}
Environment=\"HOME=${HERMES_HOME}\"
Environment=\"PATH=${HERMES_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin\"
ExecStartPre=/bin/rm -f ${HERMES_HOME}/.hermes/profiles/%i/gateway.pid
ExecStartPre=/usr/bin/curl -sf -o /dev/null http://127.0.0.1:11434/api/tags
ExecStart=${HERMES_HOME}/.local/bin/hermes -p %i gateway run
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${HERMES_HOME}${DOCKER_RW_PATH}
MemoryMax=2G

[Install]
WantedBy=multi-user.target"

if sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/hermes-profile@.service" "${HERMES_TEMPLATE_CONTENT}"; then
  sudo systemctl daemon-reload
fi

BASE_URLS_LIST=()
API_KEYS_LIST=()

while IFS=':' read -r P_USER P_PORT P_KEY; do
  [[ -z "${P_USER}" ]] && continue
  PROFILE_DIR="${HERMES_HOME}/.hermes/profiles/${P_USER}"
  sudo rmdir "${PROFILE_DIR}" 2>/dev/null || true

  if ! sudo test -f "${PROFILE_DIR}/config.yaml"; then
    sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" profile create "${P_USER}"
  fi
  sudo chmod 0700 "${PROFILE_DIR}"

  # Point Hermes profile to local Ollama OpenAI-compatible endpoint
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${P_USER}" config set model.default "${OLLAMA_MODEL}" >/dev/null
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${P_USER}" config set model.provider "custom" >/dev/null
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${P_USER}" config set model.base_url "http://127.0.0.1:11434/v1" >/dev/null
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${P_USER}" config set model.key_env "LOCAL_OLLAMA_API_KEY" >/dev/null

  # Idempotently update profile .env owned by hermes-svc
  ENV_FILE="${PROFILE_DIR}/.env"
  sudo_upsert_env "${ENV_FILE}" "LOCAL_OLLAMA_API_KEY" "ollama" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${ENV_FILE}" "API_SERVER_ENABLED" "true" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${ENV_FILE}" "API_SERVER_HOST" "127.0.0.1" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${ENV_FILE}" "API_SERVER_PORT" "${P_PORT}" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${ENV_FILE}" "API_SERVER_KEY" "${P_KEY}" "${HERMES_USER}:${HERMES_USER}" "0600"

  # Idempotently update profile config.yaml (standalone gateway + tool/sandbox policy)
  sudo -u "${HERMES_USER}" -H env -C "${HERMES_HOME}" "${HERMES_TOOLS_VENV}/bin/python" - "${PROFILE_DIR}/config.yaml" "${SANDBOX_MODE}" <<'PYEOF'
import sys, yaml, pathlib

cfg_path = pathlib.Path(sys.argv[1])
mode = sys.argv[2]
data = yaml.safe_load(cfg_path.read_text()) if cfg_path.exists() and cfg_path.stat().st_size > 0 else {}
if not isinstance(data, dict):
    data = {}

data["gateway"] = {"standalone": True}

if mode == "2":
    data["terminal"] = {
        "backend": "docker",
        "docker_image": "python:3.12-slim",
        "docker_network": "none",
        "docker_mount_cwd_to_workspace": True,
        "persistent_shell": True,
        "lifetime_seconds": 300,
        "cpu": 2,
        "memory": 4096,
    }
    data.pop("disabled_toolsets", None)
else:
    data["terminal"] = {"backend": "local"}
    data["disabled_toolsets"] = ["terminal", "code_execution", "file"]

cfg_path.write_text(yaml.safe_dump(data, sort_keys=False))
PYEOF

  sudo systemctl enable "hermes-profile@${P_USER}.service"
  sudo systemctl restart --no-block "hermes-profile@${P_USER}.service"

  BASE_URLS_LIST+=("http://127.0.0.1:${P_PORT}/v1")
  API_KEYS_LIST+=("${P_KEY}")
done < <(sudo cat "${USERS_REGISTRY}")

# ------------------------------------------------------------------------------
# Step 6: Start Loopback Open WebUI (127.0.0.1:8080) & Nginx HTTPS Reverse Proxy
# ------------------------------------------------------------------------------
if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  WEBUI_ORIGINS="https://${LAN_IP}"
  WEBUI_COOKIE_SECURE="true"
  ACCESS_URL="https://${LAN_IP}"
else
  # Plain HTTP on loopback: Secure cookies are not reliable across browsers here
  WEBUI_ORIGINS="http://127.0.0.1:${WEBUI_INTERNAL_PORT};http://localhost:${WEBUI_INTERNAL_PORT}"
  WEBUI_COOKIE_SECURE="false"
  ACCESS_URL="http://127.0.0.1:${WEBUI_INTERNAL_PORT}"
fi
echo "==> [5/7] Configuring Open WebUI (127.0.0.1:${WEBUI_INTERNAL_PORT}, access via ${ACCESS_URL})..."

EXISTING_SECRET=$(sudo_get_env_val "${WEBUI_ENV_FILE}" "WEBUI_SECRET_KEY")
if [[ -z "${EXISTING_SECRET}" ]]; then
  EXISTING_SECRET=$(openssl rand -hex 32)
fi

JOINED_URLS=$(IFS=';'; echo "${BASE_URLS_LIST[*]}")
JOINED_KEYS=$(IFS=';'; echo "${API_KEYS_LIST[*]}")

sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_SECRET_KEY" "${EXISTING_SECRET}" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_SESSION_COOKIE_SECURE" "${WEBUI_COOKIE_SECURE}" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_AUTH_COOKIE_SECURE" "${WEBUI_COOKIE_SECURE}" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "CORS_ALLOW_ORIGIN" "${WEBUI_ORIGINS}" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "FORWARDED_ALLOW_IPS" "127.0.0.1" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "ENABLE_OLLAMA_API" "false" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "ENABLE_OPENAI_API" "true" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "OPENAI_API_BASE_URLS" "${JOINED_URLS}" "root:${WEBUI_USER}" "0640"
sudo_upsert_env "${WEBUI_ENV_FILE}" "OPENAI_API_KEYS" "${JOINED_KEYS}" "root:${WEBUI_USER}" "0640"

WEBUI_DATA_DIR="${WEBUI_HOME}/data"
sudo mkdir -p "${WEBUI_DATA_DIR}"
sudo chown -R "${WEBUI_USER}:${WEBUI_USER}" "${WEBUI_DATA_DIR}"
sudo chmod 0700 "${WEBUI_DATA_DIR}"

WEBUI_UNIT_CONTENT="[Unit]
Description=Open WebUI Loopback Backend
After=network-online.target

[Service]
Type=simple
User=${WEBUI_USER}
Group=${WEBUI_USER}
WorkingDirectory=${WEBUI_HOME}
EnvironmentFile=${WEBUI_ENV_FILE}
Environment=\"HOME=${WEBUI_HOME}\"
Environment=\"PATH=${WEBUI_VENV}/bin:/usr/local/bin:/usr/bin:/bin\"
Environment=\"DATA_DIR=${WEBUI_DATA_DIR}\"
ExecStart=${WEBUI_VENV}/bin/open-webui serve --host 127.0.0.1 --port ${WEBUI_INTERNAL_PORT}
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${WEBUI_HOME}
MemoryHigh=4G
MemoryMax=6G

[Install]
WantedBy=multi-user.target"

sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/open-webui.service" "${WEBUI_UNIT_CONTENT}" || true
sudo systemctl daemon-reload
sudo systemctl enable --now open-webui.service
sudo systemctl restart open-webui.service

if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  # Generate self-signed SAN TLS certificate owned strictly by root for Nginx
  HOST_SHORT=$(hostname -s 2>/dev/null || echo "localhost")
  if ! sudo test -f "${TLS_CERT}" || ! sudo test -f "${TLS_KEY}" || \
     ! sudo openssl x509 -in "${TLS_CERT}" -noout -ext subjectAltName 2>/dev/null | grep -q "IP Address:${LAN_IP}"; then
    echo "==> Generating self-signed SAN TLS certificate for ${LAN_IP} (${HOST_SHORT})..."
    sudo openssl req -x509 -newkey rsa:2048 -sha256 -days 825 -nodes \
      -keyout "${TLS_KEY}" \
      -out "${TLS_CERT}" \
      -subj "/CN=${LAN_IP}/O=LAN AI Stack/OU=HomeLab" \
      -addext "subjectAltName=IP:${LAN_IP},DNS:${HOST_SHORT},DNS:localhost" >/dev/null 2>&1
  fi
  sudo chown root:root "${TLS_CERT}" "${TLS_KEY}"
  sudo chmod 0644 "${TLS_CERT}"
  sudo chmod 0600 "${TLS_KEY}"

  NGINX_SITE_CONTENT="server {
    listen ${LAN_IP}:80;
    server_name ${LAN_IP} ${HOST_SHORT};
    return 301 https://${LAN_IP}\$request_uri;
}

server {
    listen ${LAN_IP}:443 ssl http2;
    server_name ${LAN_IP} ${HOST_SHORT};

    ssl_certificate     ${TLS_CERT};
    ssl_certificate_key ${TLS_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 10m;

    client_max_body_size 100M;

    location / {
        proxy_pass http://127.0.0.1:${WEBUI_INTERNAL_PORT};
        proxy_http_version 1.1;

        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
    }
}"

  # Disable any default wildcard site in both sites-enabled and conf.d
  sudo find /etc/nginx/sites-enabled/ -maxdepth 1 ! -name 'lan-ai-stack.conf' -type l -delete 2>/dev/null || true
  if sudo test -f /etc/nginx/conf.d/default.conf; then
    sudo mv /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.disabled
  fi

  # Deploy to sites-enabled if nginx.conf includes it; otherwise deploy to conf.d
  if sudo grep -q 'sites-enabled' /etc/nginx/nginx.conf 2>/dev/null; then
    sudo rm -f "${NGINX_CONFD_FILE}"
    sudo_write_unit_if_changed "${NGINX_SITE_AVAIL}" "${NGINX_SITE_CONTENT}" || true
    sudo ln -sfn "${NGINX_SITE_AVAIL}" "${NGINX_SITE_ENABLED}"
  else
    sudo rm -f "${NGINX_SITE_ENABLED}" "${NGINX_SITE_AVAIL}"
    sudo_write_unit_if_changed "${NGINX_CONFD_FILE}" "${NGINX_SITE_CONTENT}" || true
  fi

  sudo nginx -t
  sudo systemctl enable --now nginx
  sudo systemctl reload nginx
fi

# ------------------------------------------------------------------------------
# Step 7: Configure Pre-Sleep VRAM Eviction & Activity-Aware Idle Auto-Suspend
# ------------------------------------------------------------------------------
echo "==> [6/7] Configuring power management (pre-sleep VRAM unload + activity-aware idle suspend)..."

# 7a. Pre-sleep VRAM eviction hook (keeps ollama.service alive while freeing all GPU memory)
SLEEP_UNIT_CONTENT="[Unit]
Description=Unload Ollama models from VRAM before sleep
Before=sleep.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'for m in \$(curl -sf http://127.0.0.1:11434/api/ps | python3 -c \"import sys, json; print(\\\" \\\".join(x[\\\"name\\\"] for x in json.load(sys.stdin).get(\\\"models\\\", [])))\" 2>/dev/null); do curl -sf http://127.0.0.1:11434/api/generate -d \"{\\\"model\\\":\\\"\$m\\\",\\\"keep_alive\\\":0}\" >/dev/null || true; done'

[Install]
WantedBy=sleep.target"

sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-stack-sleep.service" "${SLEEP_UNIT_CONTENT}" || true
sudo systemctl daemon-reload
sudo systemctl enable lan-ai-stack-sleep.service

# 7b. Activity-aware idle auto-suspend
if [[ "${IDLE_SUSPEND_MINS}" -gt 0 ]]; then
  # Disable blind GNOME/gdm3 sleep, but ensure idle-delay is non-zero so logind updates IdleHint=yes
  if command -v gsettings >/dev/null 2>&1; then
    gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' 2>/dev/null || true
    if [[ "$(gsettings get org.gnome.desktop.session idle-delay 2>/dev/null)" == "uint32 0" ]]; then
      gsettings set org.gnome.desktop.session idle-delay 300 2>/dev/null || true
    fi
  fi
  if id -u gdm >/dev/null 2>&1; then
    sudo mkdir -p /etc/dconf/db/gdm.d
    sudo_write_unit_if_changed "/etc/dconf/db/gdm.d/01-no-suspend" $'[org/gnome/settings-daemon/plugins/power]\nsleep-inactive-ac-type=\'nothing\'' && sudo dconf update || true
  fi

  # Subtract 30m OLLAMA_KEEP_ALIVE window (floor at 5m post-unload) so total idle matches target
  if [[ "${IDLE_SUSPEND_MINS}" -gt 35 ]]; then
    POST_UNLOAD_SEC=$(( (IDLE_SUSPEND_MINS - 30) * 60 ))
  else
    POST_UNLOAD_SEC=$(( IDLE_SUSPEND_MINS * 60 ))
  fi

  IDLE_SCRIPT_CONTENT="#!/usr/bin/env bash
set -euo pipefail

STAMP_FILE=\"/run/lan-ai-idle.stamp\"
IDLE_TIMEOUT_SEC=${POST_UNLOAD_SEC}
LOAD_THRESHOLD=\$(awk -v c=\"\$(nproc)\" 'BEGIN { printf \"%.2f\", c * 0.40 }')
NOW=\$(date +%s)

if [[ ! -f \"\${STAMP_FILE}\" ]]; then
  echo \"\${NOW}\" > \"\${STAMP_FILE}\"
  logger -t lan-ai-idle \"Initialized idle stamp (timeout=\${IDLE_TIMEOUT_SEC}s, load_thresh=\${LOAD_THRESHOLD})\"
  exit 0
fi

mark_active() {
  local reason=\"\$1\"
  echo \"\${NOW}\" > \"\${STAMP_FILE}\"
  logger -t lan-ai-idle \"Reset idle timer: \${reason}\"
  exit 0
}

# 1. Active or VRAM-resident Ollama models
if curl -sf http://127.0.0.1:11434/api/ps | grep -q '\"name\"'; then
  mark_active \"Ollama model loaded in VRAM\"
fi

# 2. GPU compute utilization > 5%
if command -v nvidia-smi >/dev/null 2>&1; then
  GPU_UTIL=\$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -dc '0-9')
  if [[ -n \"\${GPU_UTIL}\" && \"\${GPU_UTIL}\" -gt 5 ]]; then
    mark_active \"GPU utilization \${GPU_UTIL}% > 5%\"
  fi
fi

# 3. 1-minute CPU load >= LOAD_THRESHOLD
LOAD_1M=\$(awk '{print \$1}' /proc/loadavg)
if awk -v l=\"\${LOAD_1M}\" -v t=\"\${LOAD_THRESHOLD}\" 'BEGIN { exit (l >= t ? 0 : 1) }'; then
  mark_active \"1m CPU load \${LOAD_1M} >= \${LOAD_THRESHOLD}\"
fi

# 4. Established SSH connections
if ss -tn state established '( sport = :22 )' 2>/dev/null | grep -q ESTAB; then
  mark_active \"Active SSH connection on port 22\"
fi

# 5. Active real user sessions (ignores gdm greeter; checks IdleHint only)
while read -r SID _; do
  [[ -z \"\${SID}\" ]] && continue
  S_CLASS=\"\" S_STATE=\"\" S_IDLE=\"\" S_NAME=\"\"
  while IFS='=' read -r k v; do
    case \"\${k}\" in
      Class) S_CLASS=\"\${v}\" ;;
      State) S_STATE=\"\${v}\" ;;
      IdleHint) S_IDLE=\"\${v}\" ;;
      Name) S_NAME=\"\${v}\" ;;
    esac
  done < <(loginctl show-session \"\${SID}\" -p Class -p State -p IdleHint -p Name 2>/dev/null || true)

  [[ \"\${S_CLASS}\" != \"user\" || \"\${S_STATE}\" == \"closing\" ]] && continue

  if [[ \"\${S_IDLE}\" == \"no\" ]]; then
    mark_active \"User session \${SID} (\${S_NAME}) has IdleHint=no\"
  fi
done < <(loginctl list-sessions --no-legend 2>/dev/null)

LAST_ACTIVE=\$(cat \"\${STAMP_FILE}\" 2>/dev/null || echo \"\${NOW}\")
ELAPSED=\$(( NOW - LAST_ACTIVE ))

if [[ \"\${ELAPSED}\" -ge \"\${IDLE_TIMEOUT_SEC}\" ]]; then
  logger -t lan-ai-idle \"Idle threshold reached (\${ELAPSED}s >= \${IDLE_TIMEOUT_SEC}s); suspending host\"
  echo \"\${NOW}\" > \"\${STAMP_FILE}\"
  systemctl suspend
fi"

  sudo_write_unit_if_changed "/usr/local/sbin/lan-ai-idle-check.sh" "${IDLE_SCRIPT_CONTENT}" || true
  sudo chmod 0755 "/usr/local/sbin/lan-ai-idle-check.sh"

  WAKE_RESET_CONTENT='#!/bin/sh
if [ "$1" = "post" ]; then
  date +%s > /run/lan-ai-idle.stamp
fi'
  sudo_write_unit_if_changed "/lib/systemd/system-sleep/lan-ai-idle-reset" "${WAKE_RESET_CONTENT}" || true
  sudo chmod 0755 "/lib/systemd/system-sleep/lan-ai-idle-reset"

  IDLE_SVC_CONTENT="[Unit]
Description=Suspend host when AI stack, network, and local sessions are idle

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/lan-ai-idle-check.sh"

  IDLE_TIMER_CONTENT="[Unit]
Description=Check system and AI stack idleness every 2 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target"

  sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.service" "${IDLE_SVC_CONTENT}" || true
  sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.timer" "${IDLE_TIMER_CONTENT}" || true
  sudo systemctl daemon-reload
  sudo systemctl enable --now lan-ai-idle-suspend.timer
else
  sudo systemctl disable --now lan-ai-idle-suspend.timer 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# Step 8: Wait for Readiness & Output Status Map
# ------------------------------------------------------------------------------
echo "==> [7/7] Verifying Hermes profile endpoints, Open WebUI backend, and Nginx HTTPS..."

ALL_HERMES_READY=1
HERMES_TIMEOUT=45
while IFS=':' read -r P_USER P_PORT P_KEY; do
  [[ -z "${P_USER}" ]] && continue
  PROFILE_READY=0
  for ((i=0; i<HERMES_TIMEOUT; i+=2)); do
    if sudo systemctl is-active --quiet "hermes-profile@${P_USER}.service" && \
       curl -sf -o /dev/null -H "Authorization: Bearer ${P_KEY}" "http://127.0.0.1:${P_PORT}/v1/models"; then
      PROFILE_READY=1
      break
    fi
    sleep 2
  done
  if [[ "${PROFILE_READY}" -ne 1 ]]; then
    ALL_HERMES_READY=0
  fi
done < <(sudo cat "${USERS_REGISTRY}")

echo ""
echo "=============================================================================="
if [[ "${ALL_HERMES_READY}" -eq 1 ]]; then
  echo " Deployment Complete! All isolated services are active and listening."
else
  echo " Deployment Finished with Warnings (one or more Hermes profiles not ready)."
fi
echo "=============================================================================="
if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
  echo "  - LAN Access URL:       ${ACCESS_URL}  (via Nginx -> 127.0.0.1:${WEBUI_INTERNAL_PORT} [user: ${WEBUI_USER}])"
  echo "  - Self-Signed TLS Cert: ${TLS_CERT} (key locked to root:root 0600)"
else
  echo "  - Local Access URL:     ${ACCESS_URL}  (localhost only [user: ${WEBUI_USER}])"
  echo "  - Remote admin access:  ssh -L ${WEBUI_INTERNAL_PORT}:127.0.0.1:${WEBUI_INTERNAL_PORT} <admin>@<this-host>, then open ${ACCESS_URL}"
fi
echo "  - Ollama Backend:       http://127.0.0.1:11434/v1 (${OLLAMA_MODEL}, parallel=${OLLAMA_NUM_PARALLEL}, ctx=${OLLAMA_CONTEXT_LENGTH}) [user: ${OLLAMA_USER}]"
echo "  - Idle Auto-Suspend:    target=${IDLE_SUSPEND_MINS}m total idle (timer: $(systemctl is-active lan-ai-idle-suspend.timer 2>/dev/null || echo disabled))"
echo ""
echo "  Isolated Hermes User Endpoints (user: ${HERMES_USER}):"
while IFS=':' read -r P_USER P_PORT P_KEY; do
  [[ -z "${P_USER}" ]] && continue
  STATUS=$(sudo systemctl is-active "hermes-profile@${P_USER}.service" || true)
  if curl -sf -o /dev/null -H "Authorization: Bearer ${P_KEY}" "http://127.0.0.1:${P_PORT}/v1/models"; then
    PORT_STATE="authenticated & listening"
  else
    PORT_STATE="not listening"
  fi
  printf "    * %-12s -> http://127.0.0.1:%-5s/v1  [systemd: %s, port: %s]\n" "${P_USER}" "${P_PORT}" "${STATUS}" "${PORT_STATE}"
done < <(sudo cat "${USERS_REGISTRY}")
echo "=============================================================================="

if [[ "${ALL_HERMES_READY}" -ne 1 ]]; then
  echo "Check failing Hermes logs with: sudo journalctl -u 'hermes-profile@*.service' -n 30 --no-pager"
  exit 1
fi

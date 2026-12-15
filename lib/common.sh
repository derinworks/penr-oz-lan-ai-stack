#!/usr/bin/env bash
# ==============================================================================
# Shared cross-platform constants & orchestration helpers for penr-oz-lan-ai-stack
# Compatible with Bash 3.2+ (macOS default /bin/bash) and Bash 5.x (Ubuntu Linux)
# ==============================================================================

# Dedicated non-sudo service accounts & internal ports
OLLAMA_USER="ollama"
HERMES_USER="hermes-svc"
HERMES_HOME="/var/lib/hermes-svc"
WEBUI_USER="openwebui-svc"
WEBUI_HOME="/var/lib/openwebui-svc"
WEBUI_INTERNAL_PORT="8080"

# Root-managed state, TLS & registry paths
STATE_DIR="/etc/lan-ai-stack"
TLS_DIR="${STATE_DIR}/tls"
TLS_CERT="${TLS_DIR}/webui.crt"
TLS_KEY="${TLS_DIR}/webui.key"
USERS_REGISTRY="${STATE_DIR}/users.registry"
STACK_CONF="${STATE_DIR}/stack.conf"
WEBUI_ENV_FILE="${STATE_DIR}/webui.env"
UV_BIN="/usr/local/bin/uv"

# Defaults overridden by OS adapter libraries
ROOT_GROUP="root"
STACK_OS=""
HERMES_DOCKER_HOST=""

detect_os() {
  local uname_s
  uname_s="$(uname -s)"
  case "${uname_s}" in
    Linux)  STACK_OS="linux" ;;
    Darwin) STACK_OS="macos" ;;
    *)
      echo "Error: Unsupported operating system '${uname_s}'. Supported: Linux (Ubuntu) and macOS (Darwin)." >&2
      exit 1
      ;;
  esac
}

load_os_lib() {
  local base_dir="$1"
  detect_os
  local os_lib="${base_dir}/lib/${STACK_OS}.sh"
  if [[ ! -f "${os_lib}" ]]; then
    echo "Error: OS adapter library not found: ${os_lib}" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  source "${os_lib}"
}

require_non_root_admin() {
  if [[ "${EUID}" -eq 0 ]]; then
    echo "Error: Run this script as your standard sudo-capable admin user (not directly as root)." >&2
    exit 1
  fi
  echo "==> Validating admin sudo privileges..."
  sudo -v
}

# ------------------------------------------------------------------------------
# Idempotent Root-Privileged File Helpers
# ------------------------------------------------------------------------------
sudo_upsert_env() {
  local file="$1" key="$2" val="$3" owner="${4:-root:${ROOT_GROUP}}" mode="${5:-0600}"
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

sudo_write_file_if_changed() {
  local target_path="$1" content="$2" mode="${3:-0644}"
  local tmp_file="${target_path}.tmp"
  sudo mkdir -p "$(dirname "$target_path")"
  printf '%s\n' "$content" | sudo tee "$tmp_file" >/dev/null
  if ! sudo test -f "$target_path" || ! sudo cmp -s "$tmp_file" "$target_path"; then
    sudo mv "$tmp_file" "$target_path"
    sudo chown "root:${ROOT_GROUP}" "$target_path"
    sudo chmod "$mode" "$target_path"
    return 0 # Changed
  else
    sudo rm -f "$tmp_file"
    return 1 # Unchanged
  fi
}

sudo_write_unit_if_changed() {
  sudo_write_file_if_changed "$1" "$2" "${3:-0644}"
}

ensure_state_dirs() {
  sudo mkdir -p "${STATE_DIR}"
  sudo chown "root:${WEBUI_USER}" "${STATE_DIR}"
  sudo chmod 0750 "${STATE_DIR}"

  # TLS private key directory is locked strictly to root for Nginx master process
  sudo mkdir -p "${TLS_DIR}"
  sudo chown "root:${ROOT_GROUP}" "${TLS_DIR}"
  sudo chmod 0700 "${TLS_DIR}"

  if ! sudo test -f "${USERS_REGISTRY}"; then
    sudo touch "${USERS_REGISTRY}"
  fi
  sudo chown "root:${ROOT_GROUP}" "${USERS_REGISTRY}"
  sudo chmod 0600 "${USERS_REGISTRY}"
}

register_users() {
  local input_users="$1"
  local raw_user clean_user last_port next_port new_key
  for raw_user in ${input_users}; do
    clean_user=$(printf '%s' "${raw_user}" | tr -cd '[:alnum:]_-' | tr '[:upper:]' '[:lower:]')
    [[ -z "${clean_user}" ]] && continue
    if ! sudo grep -qE "^${clean_user}:" "${USERS_REGISTRY}"; then
      last_port=$(sudo awk -F':' 'BEGIN{max=8641} $2>max{max=$2} END{print max}' "${USERS_REGISTRY}")
      next_port=$((last_port + 1))
      new_key=$(openssl rand -hex 32)
      printf '%s:%s:%s\n' "${clean_user}" "${next_port}" "${new_key}" | sudo tee -a "${USERS_REGISTRY}" >/dev/null
    fi
  done
  sudo chmod 0600 "${USERS_REGISTRY}"

  USER_COUNT=$(sudo grep -cvE '^[[:space:]]*$' "${USERS_REGISTRY}" 2>/dev/null || true)
  USER_COUNT=$(printf '%s' "${USER_COUNT}" | tr -dc '0-9')
  if [[ -z "${USER_COUNT}" || "${USER_COUNT}" -lt 1 ]]; then
    USER_COUNT=1
  fi
}

# ------------------------------------------------------------------------------
# Shared Runtime Readiness, Python/uv Provisioning & Config Generators
# ------------------------------------------------------------------------------
wait_for_ollama_ready() {
  echo "==> Waiting for Ollama API on 127.0.0.1:11434..."
  local ollama_ready=0 i
  for ((i=0; i<30; i++)); do
    if curl -sf -o /dev/null http://127.0.0.1:11434/api/tags; then
      ollama_ready=1
      break
    fi
    sleep 1
  done

  if [[ "${ollama_ready}" -ne 1 ]]; then
    echo "Error: Ollama failed to listen on 127.0.0.1:11434." >&2
    os_print_ollama_logs
    exit 1
  fi
}

install_uv_and_python_stacks() {
  echo "==> [3/7] Installing uv, Hermes Agent (${HERMES_USER}), and Open WebUI (${WEBUI_USER})..."
  rm -f "${HOME}/.local/bin/uv" "${HOME}/.local/bin/uvx"

  if [[ ! -x "${UV_BIN}" ]]; then
    sudo mkdir -p "$(dirname "${UV_BIN}")"
    curl -LsSf https://astral.sh/uv/install.sh | sudo env UV_INSTALL_DIR="$(dirname "${UV_BIN}")" UV_NO_MODIFY_PATH=1 sh
  fi

  # Provision helper venv with PyYAML inside hermes-svc home
  HERMES_TOOLS_VENV="${HERMES_HOME}/.venvs/tools"
  if ! sudo test -x "${HERMES_TOOLS_VENV}/bin/python"; then
    os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${UV_BIN}" --no-config venv "${HERMES_TOOLS_VENV}" --python 3.12
  fi
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${UV_BIN}" --no-config pip install --python "${HERMES_TOOLS_VENV}/bin/python" pyyaml

  # Install Hermes Agent strictly inside non-sudo hermes-svc home
  if ! sudo test -x "${HERMES_HOME}/.local/bin/hermes"; then
    os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" env PATH="$(os_service_path "${HERMES_HOME}/.local/bin")" \
      bash -c 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive'
  fi

  # Install Open WebUI strictly inside non-sudo openwebui-svc home
  WEBUI_VENV="${WEBUI_HOME}/.venvs/open-webui"
  if ! sudo test -x "${WEBUI_VENV}/bin/python"; then
    os_run_as_user "${WEBUI_USER}" "${WEBUI_HOME}" "${UV_BIN}" --no-config venv "${WEBUI_VENV}" --python 3.12
  fi
  os_run_as_user "${WEBUI_USER}" "${WEBUI_HOME}" "${UV_BIN}" --no-config pip install --python "${WEBUI_VENV}/bin/python" open-webui
}

configure_hermes_profile_common() {
  local p_user="$1" p_port="$2" p_key="$3" ollama_model="$4" sandbox_mode="$5"
  local profile_dir="${HERMES_HOME}/.hermes/profiles/${p_user}"
  local env_file="${profile_dir}/.env"

  sudo rmdir "${profile_dir}" 2>/dev/null || true

  if ! sudo test -f "${profile_dir}/config.yaml"; then
    os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" profile create "${p_user}"
  fi
  sudo chmod 0700 "${profile_dir}"

  # Point Hermes profile to local Ollama OpenAI-compatible endpoint
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${p_user}" config set model.default "${ollama_model}" >/dev/null
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${p_user}" config set model.provider "custom" >/dev/null
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${p_user}" config set model.base_url "http://127.0.0.1:11434/v1" >/dev/null
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_HOME}/.local/bin/hermes" -p "${p_user}" config set model.key_env "LOCAL_OLLAMA_API_KEY" >/dev/null

  # Idempotently update profile .env owned by hermes-svc
  sudo_upsert_env "${env_file}" "LOCAL_OLLAMA_API_KEY" "ollama" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${env_file}" "API_SERVER_ENABLED" "true" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${env_file}" "API_SERVER_HOST" "127.0.0.1" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${env_file}" "API_SERVER_PORT" "${p_port}" "${HERMES_USER}:${HERMES_USER}" "0600"
  sudo_upsert_env "${env_file}" "API_SERVER_KEY" "${p_key}" "${HERMES_USER}:${HERMES_USER}" "0600"
  if [[ "${sandbox_mode}" == "2" && -n "${HERMES_DOCKER_HOST}" ]]; then
    sudo_upsert_env "${env_file}" "DOCKER_HOST" "${HERMES_DOCKER_HOST}" "${HERMES_USER}:${HERMES_USER}" "0600"
  fi

  # Idempotently update profile config.yaml (standalone gateway + tool/sandbox policy)
  os_run_as_user "${HERMES_USER}" "${HERMES_HOME}" "${HERMES_TOOLS_VENV}/bin/python" - "${profile_dir}/config.yaml" "${sandbox_mode}" <<'PYEOF'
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
}

configure_webui_env_common() {
  local exposure_mode="$1" lan_ip="$2" joined_urls="$3" joined_keys="$4"

  if [[ "${exposure_mode}" == "lan" ]]; then
    WEBUI_ORIGINS="https://${lan_ip}"
    WEBUI_COOKIE_SECURE="true"
    ACCESS_URL="https://${lan_ip}"
  else
    # Plain HTTP on loopback: Secure cookies are not reliable across browsers here
    WEBUI_ORIGINS="http://127.0.0.1:${WEBUI_INTERNAL_PORT};http://localhost:${WEBUI_INTERNAL_PORT}"
    WEBUI_COOKIE_SECURE="false"
    ACCESS_URL="http://127.0.0.1:${WEBUI_INTERNAL_PORT}"
  fi
  echo "==> [5/7] Configuring Open WebUI (127.0.0.1:${WEBUI_INTERNAL_PORT}, access via ${ACCESS_URL})..."

  local existing_secret
  existing_secret=$(sudo_get_env_val "${WEBUI_ENV_FILE}" "WEBUI_SECRET_KEY")
  if [[ -z "${existing_secret}" ]]; then
    existing_secret=$(openssl rand -hex 32)
  fi

  sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_SECRET_KEY" "${existing_secret}" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_SESSION_COOKIE_SECURE" "${WEBUI_COOKIE_SECURE}" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "WEBUI_AUTH_COOKIE_SECURE" "${WEBUI_COOKIE_SECURE}" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "CORS_ALLOW_ORIGIN" "${WEBUI_ORIGINS}" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "FORWARDED_ALLOW_IPS" "127.0.0.1" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "ENABLE_OLLAMA_API" "false" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "ENABLE_OPENAI_API" "true" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "OPENAI_API_BASE_URLS" "${joined_urls}" "root:${WEBUI_USER}" "0640"
  sudo_upsert_env "${WEBUI_ENV_FILE}" "OPENAI_API_KEYS" "${joined_keys}" "root:${WEBUI_USER}" "0640"

  WEBUI_DATA_DIR="${WEBUI_HOME}/data"
  sudo mkdir -p "${WEBUI_DATA_DIR}"
  sudo chown -R "${WEBUI_USER}:${WEBUI_USER}" "${WEBUI_DATA_DIR}"
  sudo chmod 0700 "${WEBUI_DATA_DIR}"
}

ensure_tls_san_cert() {
  local lan_ip="$1" host_short="$2"
  local openssl_bin
  openssl_bin="$(os_openssl_bin)"

  if ! sudo test -f "${TLS_CERT}" || ! sudo test -f "${TLS_KEY}" || \
     ! sudo "${openssl_bin}" x509 -in "${TLS_CERT}" -noout -text 2>/dev/null | grep -q "IP Address:${lan_ip}"; then
    echo "==> Generating self-signed SAN TLS certificate for ${lan_ip} (${host_short})..."
    local tmp_cnf
    tmp_cnf="$(mktemp)"
    cat > "${tmp_cnf}" <<EOF
[req]
default_bits = 2048
prompt = no
default_md = sha256
x509_extensions = v3_req
distinguished_name = dn

[dn]
CN = ${lan_ip}
O = LAN AI Stack
OU = HomeLab

[v3_req]
subjectAltName = IP:${lan_ip},DNS:${host_short},DNS:localhost
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
EOF
    sudo "${openssl_bin}" req -x509 -newkey rsa:2048 -sha256 -days 825 -nodes \
      -keyout "${TLS_KEY}" \
      -out "${TLS_CERT}" \
      -config "${tmp_cnf}" >/dev/null 2>&1
    rm -f "${tmp_cnf}"
  fi
  sudo chown "root:${ROOT_GROUP}" "${TLS_CERT}" "${TLS_KEY}"
  sudo chmod 0644 "${TLS_CERT}"
  sudo chmod 0600 "${TLS_KEY}"
}

render_nginx_site_config() {
  local lan_ip="$1" host_short="$2"
  cat <<EOF
server {
    listen ${lan_ip}:80;
    server_name ${lan_ip} ${host_short};
    return 301 https://${lan_ip}\$request_uri;
}

server {
    listen ${lan_ip}:443 ssl http2;
    server_name ${lan_ip} ${host_short};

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
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
    }
}
EOF
}

compute_post_unload_sec() {
  local idle_mins="$1"
  if [[ "${idle_mins}" -gt 35 ]]; then
    echo $(( (idle_mins - 30) * 60 ))
  else
    echo $(( idle_mins * 60 ))
  fi
}

verify_hermes_profiles_and_print_summary() {
  echo "==> [7/7] Verifying Hermes profile endpoints, Open WebUI backend, and network listener..."

  local all_hermes_ready=1 hermes_timeout=45
  local p_user p_port p_key profile_ready i status port_state

  while IFS=':' read -r p_user p_port p_key; do
    [[ -z "${p_user}" ]] && continue
    profile_ready=0
    for ((i=0; i<hermes_timeout; i+=2)); do
      if os_hermes_is_active "${p_user}" && \
         curl -sf -o /dev/null -H "Authorization: Bearer ${p_key}" "http://127.0.0.1:${p_port}/v1/models"; then
        profile_ready=1
        break
      fi
      sleep 2
    done
    if [[ "${profile_ready}" -ne 1 ]]; then
      all_hermes_ready=0
    fi
  done < <(sudo cat "${USERS_REGISTRY}")

  echo ""
  echo "=============================================================================="
  if [[ "${all_hermes_ready}" -eq 1 ]]; then
    echo " Deployment Complete! All isolated services are active and listening."
  else
    echo " Deployment Finished with Warnings (one or more Hermes profiles not ready)."
  fi
  echo "=============================================================================="
  echo "  - Platform:             ${STACK_OS} (${SERVICE_MGR_NAME})"
  if [[ "${EXPOSURE_MODE}" == "lan" ]]; then
    echo "  - LAN Access URL:       ${ACCESS_URL}  (via Nginx -> 127.0.0.1:${WEBUI_INTERNAL_PORT} [user: ${WEBUI_USER}])"
    echo "  - Self-Signed TLS Cert: ${TLS_CERT} (key locked to root:${ROOT_GROUP} 0600)"
  else
    echo "  - Local Access URL:     ${ACCESS_URL}  (localhost only [user: ${WEBUI_USER}])"
    echo "  - Remote admin access:  ssh -L ${WEBUI_INTERNAL_PORT}:127.0.0.1:${WEBUI_INTERNAL_PORT} <admin>@<this-host>, then open ${ACCESS_URL}"
  fi
  echo "  - Ollama Backend:       http://127.0.0.1:11434/v1 (${OLLAMA_MODEL}, parallel=${OLLAMA_NUM_PARALLEL}, ctx=${OLLAMA_CONTEXT_LENGTH}) [user: ${OLLAMA_USER}]"
  echo "  - Idle Auto-Suspend:    target=${IDLE_SUSPEND_MINS}m total idle (watchdog: $(os_idle_timer_status))"
  echo ""
  echo "  Isolated Hermes User Endpoints (user: ${HERMES_USER}):"
  while IFS=':' read -r p_user p_port p_key; do
    [[ -z "${p_user}" ]] && continue
    status="$(os_hermes_status_label "${p_user}")"
    if curl -sf -o /dev/null -H "Authorization: Bearer ${p_key}" "http://127.0.0.1:${p_port}/v1/models"; then
      port_state="authenticated & listening"
    else
      port_state="not listening"
    fi
    printf "    * %-12s -> http://127.0.0.1:%-5s/v1  [%s: %s, port: %s]\n" \
      "${p_user}" "${p_port}" "${SERVICE_MGR_NAME}" "${status}" "${port_state}"
  done < <(sudo cat "${USERS_REGISTRY}")
  echo "=============================================================================="

  if [[ "${all_hermes_ready}" -ne 1 ]]; then
    os_hermes_failure_hint
    exit 1
  fi
}

# ------------------------------------------------------------------------------
# Shared Open WebUI Maintenance Helpers
# ------------------------------------------------------------------------------
backup_webui_db_common() {
  # Stop Open WebUI before backing up so SQLite WAL state is flushed cleanly
  if os_webui_is_active; then
    echo "Error: Open WebUI service is still running. Stop it first ($(os_webui_stop_hint)) so SQLite WAL writes are flushed." >&2
    exit 1
  fi

  local db_path="${WEBUI_HOME}/data/webui.db"
  local backup_path="${db_path}.bak.$(date +%F-%H%M)"
  os_copy_preserve "${db_path}" "${backup_path}"
  echo "Backup created: ${backup_path}"
}

upgrade_webui_common() {
  local script_dir="$1"
  os_webui_stop
  "${script_dir}/open-webui-backup.sh"
  os_run_as_user "${WEBUI_USER}" "${WEBUI_HOME}" \
    "${UV_BIN}" --no-config pip install --upgrade \
    --python "${WEBUI_HOME}/.venvs/open-webui/bin/python" open-webui
  os_webui_start
  os_webui_tail_logs
}

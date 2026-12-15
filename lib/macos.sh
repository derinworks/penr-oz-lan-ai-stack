#!/usr/bin/env bash
# ==============================================================================
# macOS (Darwin + launchd + Homebrew + PF) OS adapter for penr-oz-lan-ai-stack
# Compatible with Apple Silicon (M-series) & Intel Macs and stock /bin/bash 3.2
# ==============================================================================

ROOT_GROUP="wheel"
SERVICE_MGR_NAME="launchd"
OLLAMA_HOME="/var/lib/ollama"
LAUNCHD_DIR="/Library/LaunchDaemons"
LOG_DIR="/var/log/lan-ai-stack"

if command -v brew >/dev/null 2>&1; then
  BREW_PREFIX="$(brew --prefix)"
elif [[ "$(uname -m)" == "arm64" ]]; then
  BREW_PREFIX="/opt/homebrew"
else
  BREW_PREFIX="/usr/local"
fi

NGINX_MACOS_CONF="${STATE_DIR}/nginx.conf"
NGINX_MACOS_SITE="${STATE_DIR}/nginx-lan.conf"
PF_ANCHOR_NAME="com.lan-ai-stack"
PF_ANCHOR_FILE="/etc/pf.anchors/${PF_ANCHOR_NAME}"

HOST_SETUP_PROMPT="Configure Homebrew prerequisites and macOS PF firewall rules? (y/N): "
LAN_IP_PROMPT="macOS LAN IP for Nginx HTTPS reverse proxy"
LAN_SUBNET_PROMPT="LAN Subnet CIDR for PF firewall"

macos_nginx_bin() {
  if [[ -x "${BREW_PREFIX}/bin/nginx" ]]; then
    echo "${BREW_PREFIX}/bin/nginx"
  elif command -v nginx >/dev/null 2>&1; then
    command -v nginx
  else
    echo "${BREW_PREFIX}/bin/nginx"
  fi
}

macos_ollama_bin() {
  if [[ -x "${BREW_PREFIX}/bin/ollama" ]]; then
    echo "${BREW_PREFIX}/bin/ollama"
  elif [[ -x "/usr/local/bin/ollama" ]]; then
    echo "/usr/local/bin/ollama"
  elif [[ -x "/Applications/Ollama.app/Contents/Resources/ollama" ]]; then
    echo "/Applications/Ollama.app/Contents/Resources/ollama"
  elif command -v ollama >/dev/null 2>&1; then
    command -v ollama
  else
    echo "${BREW_PREFIX}/bin/ollama"
  fi
}

os_openssl_bin() {
  if [[ -x "${BREW_PREFIX}/opt/openssl@3/bin/openssl" ]]; then
    echo "${BREW_PREFIX}/opt/openssl@3/bin/openssl"
  else
    echo "/usr/bin/openssl"
  fi
}

os_service_path() {
  local extra="${1:-}"
  local base="${BREW_PREFIX}/bin:${BREW_PREFIX}/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  if [[ -n "${extra}" ]]; then
    echo "${extra}:${base}"
  else
    echo "${base}"
  fi
}

os_run_as_user() {
  local svc_user="$1" workdir="$2"
  shift 2
  # Start from /tmp so /bin/sh never calls getcwd() inside a restricted admin directory
  (
    cd /tmp
    sudo -u "${svc_user}" -H sh -c 'cd "$1" && shift && exec "$@"' _ "${workdir}" "$@"
  )
}

macos_next_system_id() {
  local candidate=420
  while dscl . -list /Users UniqueID 2>/dev/null | awk '{print $2}' | grep -qx "${candidate}" || \
        dscl . -list /Groups PrimaryGroupID 2>/dev/null | awk '{print $2}' | grep -qx "${candidate}"; do
    candidate=$((candidate + 1))
    if [[ "${candidate}" -ge 499 ]]; then
      echo "Error: No free system UID/GID found in 420-498 range." >&2
      exit 1
    fi
  done
  echo "${candidate}"
}

os_ensure_service_user() {
  local svc_user="$1" svc_home="$2"
  if ! id -u "${svc_user}" >/dev/null 2>&1; then
    local next_id
    next_id="$(macos_next_system_id)"
    if ! dscl . -read "/Groups/${svc_user}" >/dev/null 2>&1; then
      sudo dscl . -create "/Groups/${svc_user}"
      sudo dscl . -create "/Groups/${svc_user}" PrimaryGroupID "${next_id}"
      sudo dscl . -create "/Groups/${svc_user}" RealName "${svc_user} Service Group"
      sudo dscl . -create "/Groups/${svc_user}" Password "*"
    fi
    sudo dscl . -create "/Users/${svc_user}"
    sudo dscl . -create "/Users/${svc_user}" UserShell "/usr/bin/false"
    sudo dscl . -create "/Users/${svc_user}" RealName "${svc_user} Service Account"
    sudo dscl . -create "/Users/${svc_user}" UniqueID "${next_id}"
    sudo dscl . -create "/Users/${svc_user}" PrimaryGroupID "${next_id}"
    sudo dscl . -create "/Users/${svc_user}" NFSHomeDirectory "${svc_home}"
    sudo dscl . -create "/Users/${svc_user}" Password "*"
    sudo dscl . -create "/Users/${svc_user}" IsHidden 1
  fi
  sudo mkdir -p "${svc_home}" "${LOG_DIR}"
  sudo chown "root:${ROOT_GROUP}" "${LOG_DIR}"
  sudo chmod 0755 "${LOG_DIR}"
  # Non-recursive chown: avoids EPERM on macOS App-Management-protected .app bundles (e.g., CuaDriver.app)
  sudo chown "${svc_user}:${svc_user}" "${svc_home}"
  sudo chmod 0750 "${svc_home}"
}

macos_launchd_bootout() {
  local label="$1"
  sudo launchctl bootout "system/${label}" 2>/dev/null || true
}

macos_launchd_bootstrap_and_kickstart() {
  local label="$1" plist="$2"
  local attempt
  sudo chown "root:${ROOT_GROUP}" "${plist}"
  sudo chmod 0644 "${plist}"
  sudo launchctl bootout "system/${label}" 2>/dev/null || true
  for attempt in 1 2 3; do
    if sudo launchctl bootstrap system "${plist}" 2>/dev/null; then
      break
    fi
    if [[ "${attempt}" -eq 3 ]]; then
      sudo launchctl bootstrap system "${plist}"
    fi
    sleep 1
  done
  sudo launchctl kickstart -k "system/${label}" 2>/dev/null || true
}

macos_launchd_is_running() {
  local label="$1"
  sudo launchctl print "system/${label}" 2>/dev/null | grep -q "state = running"
}

macos_bootout_all_stack_daemons() {
  local plist label
  for plist in "${LAUNCHD_DIR}"/com.lan-ai-stack.*.plist; do
    [[ -e "${plist}" ]] || continue
    label="$(basename "${plist}" .plist)"
    macos_launchd_bootout "${label}"
  done
}

os_cleanup_runtime() {
  echo "==> Cleaning runtime state (stopping launchd services and clearing stale PIDs)..."
  macos_bootout_all_stack_daemons
  sudo rm -f "${HERMES_HOME}"/.hermes/profiles/*/gateway.pid /var/run/lan-ai-idle.stamp
}

os_cleanup_full_reset() {
  echo "==> Performing full state reset (preserving venvs and downloaded Ollama models)..."
  macos_bootout_all_stack_daemons
  sudo rm -f "${LAUNCHD_DIR}"/com.lan-ai-stack.*.plist \
             "/usr/local/sbin/lan-ai-idle-check.sh" \
             "/usr/local/sbin/lan-ai-open-webui-launch.sh" \
             "/usr/local/sbin/lan-ai-hermes-launch.sh" \
             "${PF_ANCHOR_FILE}"
  sudo pfctl -a "${PF_ANCHOR_NAME}" -F all 2>/dev/null || true
  sudo rm -rf "${STATE_DIR}" "${HERMES_HOME}/.hermes/profiles"
}

os_detect_network_defaults() {
  DEFAULT_IFACE="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')"
  if [[ -z "${DEFAULT_IFACE}" ]]; then
    DEFAULT_IFACE="en0"
  fi
  DEFAULT_LAN_IP="$(ipconfig getifaddr "${DEFAULT_IFACE}" 2>/dev/null || true)"
  if [[ -z "${DEFAULT_LAN_IP}" ]]; then
    DEFAULT_LAN_IP="$(ifconfig "${DEFAULT_IFACE}" 2>/dev/null | awk '/inet /{print $2; exit}')"
  fi

  local hex_mask=""
  hex_mask="$(ifconfig "${DEFAULT_IFACE}" 2>/dev/null | awk '/inet /{for(i=1;i<=NF;i++) if($i=="netmask") {print $(i+1); exit}}')"
  if [[ -n "${DEFAULT_LAN_IP}" && -n "${hex_mask}" ]]; then
    DEFAULT_SUBNET="$(python3 - "${DEFAULT_LAN_IP}" "${hex_mask}" <<'PYEOF'
import sys, ipaddress
ip_str, mask_hex = sys.argv[1], sys.argv[2]
mask_int = int(mask_hex, 16)
prefix = bin(mask_int).count("1")
net = ipaddress.IPv4Network(f"{ip_str}/{prefix}", strict=False)
print(str(net))
PYEOF
)"
  else
    DEFAULT_SUBNET=""
  fi
}

macos_pf_ensure_anchor_loaded() {
  local pf_conf="/etc/pf.conf"
  if [[ ! -f "${pf_conf}.pre-lan-ai-stack" ]]; then
    sudo cp -p "${pf_conf}" "${pf_conf}.pre-lan-ai-stack"
  fi
  if ! sudo grep -qE "anchor \"${PF_ANCHOR_NAME}\"" "${pf_conf}"; then
    printf '\n# Added by penr-oz-lan-ai-stack\nanchor "%s"\nload anchor "%s" from "%s"\n' \
      "${PF_ANCHOR_NAME}" "${PF_ANCHOR_NAME}" "${PF_ANCHOR_FILE}" | sudo tee -a "${pf_conf}" >/dev/null
  fi
  sudo pfctl -nf "${pf_conf}"
  sudo pfctl -f "${pf_conf}" 2>/dev/null || true
  sudo pfctl -e 2>/dev/null || true
}

os_close_lan_exposure() {
  local prev_iface="$1" prev_ip="$2" prev_subnet="$3"
  echo "==> Localhost mode: stopping LAN Nginx LaunchDaemon and flushing PF web anchor..."
  macos_launchd_bootout "com.lan-ai-stack.nginx"
  sudo rm -f "${LAUNCHD_DIR}/com.lan-ai-stack.nginx.plist" "${NGINX_MACOS_SITE}" "${NGINX_MACOS_CONF}"
  sudo rm -f "${PF_ANCHOR_FILE}"
  sudo pfctl -a "${PF_ANCHOR_NAME}" -F all 2>/dev/null || true
}

os_install_host_prereqs_and_firewall() {
  local run_host_setup="$1" exposure_mode="$2" sandbox_mode="$3" lan_iface="$4" lan_ip="$5" lan_subnet="$6"

  if ! command -v brew >/dev/null 2>&1; then
    echo "Error: Homebrew is required on macOS. Install it from https://brew.sh and re-run." >&2
    exit 1
  fi

  if [[ "${run_host_setup}" =~ ^[Yy]$ ]]; then
    echo "==> [1/7] Installing Homebrew prerequisites and configuring macOS PF firewall..."
    local brew_pkgs=(curl git openssl@3 python@3.12 zstd)
    [[ "${exposure_mode}" == "lan" ]] && brew_pkgs+=(nginx)
    # Homebrew must run as the standard admin user (never as root)
    brew install "${brew_pkgs[@]}"

    if [[ "${exposure_mode}" == "lan" && -n "${lan_iface}" && -n "${lan_ip}" && -n "${lan_subnet}" ]]; then
      local pf_rules="# Managed by penr-oz-lan-ai-stack
pass in quick on ${lan_iface} proto tcp from ${lan_subnet} to ${lan_ip} port { 80, 443 } keep state
block in quick on ${lan_iface} proto tcp from any to ${lan_ip} port { 80, 443, 8080, 11434 }
block in quick on ${lan_iface} proto tcp from any to ${lan_ip} port 8642:8699"
      sudo_write_file_if_changed "${PF_ANCHOR_FILE}" "${pf_rules}" "0644" || true
      macos_pf_ensure_anchor_loaded
    fi
  else
    echo "==> [1/7] Skipping full Homebrew/PF setup (ensuring required packages are installed)..."
    if [[ "${exposure_mode}" == "lan" ]] && [[ ! -x "$(macos_nginx_bin)" ]]; then
      brew install nginx
    fi
  fi

  if [[ "${sandbox_mode}" == "2" ]]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "==> Installing docker CLI and Colima via Homebrew for air-gapped code sandbox..."
      brew install docker colima
    fi
    if [[ -z "$(macos_detect_docker_socket)" ]]; then
      if command -v colima >/dev/null 2>&1; then
        echo "==> Starting Colima Linux VM for Hermes Docker sandboxes..."
        colima start --cpu 2 --memory 4 || true
      else
        echo "Warning: No active Docker socket found. Start OrbStack, Colima, or Docker Desktop before using Option 2." >&2
      fi
    fi
  fi
}

macos_detect_docker_socket() {
  local sock
  for sock in \
    "${HOME}/.orbstack/run/docker.sock" \
    "${HOME}/.colima/default/docker.sock" \
    "${HOME}/.docker/run/docker.sock" \
    "/var/run/docker.sock"; do
    if [[ -S "${sock}" ]]; then
      echo "${sock}"
      return 0
    fi
  done
  echo ""
}

os_compute_ollama_budget() {
  local model_choice="$1" user_count="$2"
  local mem_bytes mem_gb
  mem_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 17179869184)"
  mem_gb=$(( mem_bytes / 1024 / 1024 / 1024 ))

  # Size concurrency & context against Apple Silicon unified memory
  if [[ "${model_choice}" == "2" ]]; then
    # gemma4:26b MoE (~17 GB): fits fully in unified GPU memory on >= 32 GB Macs
    if [[ "${mem_gb}" -ge 32 ]]; then
      if [[ "${user_count}" -le 1 ]]; then
        OLLAMA_NUM_PARALLEL=1
        OLLAMA_CONTEXT_LENGTH=32768
      else
        OLLAMA_NUM_PARALLEL=2
        OLLAMA_CONTEXT_LENGTH=16384
      fi
    else
      OLLAMA_NUM_PARALLEL=1
      OLLAMA_CONTEXT_LENGTH=8192
    fi
  elif [[ "${model_choice}" == "3" ]]; then
    OLLAMA_NUM_PARALLEL=$(( user_count > 2 ? 2 : user_count ))
    OLLAMA_CONTEXT_LENGTH=16384
  else
    # gemma4:12b (~9 GB)
    if [[ "${mem_gb}" -ge 24 ]]; then
      if [[ "${user_count}" -le 1 ]]; then
        OLLAMA_NUM_PARALLEL=1
        OLLAMA_CONTEXT_LENGTH=32768
      elif [[ "${user_count}" -eq 2 ]]; then
        OLLAMA_NUM_PARALLEL=2
        OLLAMA_CONTEXT_LENGTH=32768
      else
        OLLAMA_NUM_PARALLEL=3
        OLLAMA_CONTEXT_LENGTH=16384
      fi
    else
      OLLAMA_NUM_PARALLEL=1
      OLLAMA_CONTEXT_LENGTH=16384
    fi
  fi
}

os_print_ollama_logs() {
  sudo tail -n 30 "${LOG_DIR}/ollama.err.log" "${LOG_DIR}/ollama.out.log" 2>/dev/null || true
}

os_install_and_configure_ollama() {
  local ollama_model="$1" num_parallel="$2" ctx_len="$3"

  echo "==> [2/7] Installing and tuning Ollama for ${ollama_model} (${USER_COUNT} user(s), macOS launchd)..."
  os_ensure_service_user "${OLLAMA_USER}" "${OLLAMA_HOME}"

  local ollama_bin
  ollama_bin="$(macos_ollama_bin)"
  if [[ ! -x "${ollama_bin}" ]]; then
    brew install ollama
    ollama_bin="$(macos_ollama_bin)"
  fi

  # Stop any user-level Homebrew Ollama service to avoid port 11434 conflict
  brew services stop ollama >/dev/null 2>&1 || true

  sudo mkdir -p "${OLLAMA_HOME}/.ollama/models" "${LOG_DIR}"
  sudo chown "${OLLAMA_USER}:${OLLAMA_USER}" "${OLLAMA_HOME}" "${OLLAMA_HOME}/.ollama" "${OLLAMA_HOME}/.ollama/models"
  sudo touch "${LOG_DIR}/ollama.out.log" "${LOG_DIR}/ollama.err.log"
  sudo chown "${OLLAMA_USER}:${OLLAMA_USER}" "${LOG_DIR}/ollama.out.log" "${LOG_DIR}/ollama.err.log"

  local plist_path="${LAUNCHD_DIR}/com.lan-ai-stack.ollama.plist"
  local plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key>
  <string>com.lan-ai-stack.ollama</string>
  <key>UserName</key>
  <string>${OLLAMA_USER}</string>
  <key>GroupName</key>
  <string>${OLLAMA_USER}</string>
  <key>WorkingDirectory</key>
  <string>${OLLAMA_HOME}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${ollama_bin}</string>
    <string>serve</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>${OLLAMA_HOME}</string>
    <key>PATH</key>
    <string>$(os_service_path)</string>
    <key>OLLAMA_HOST</key>
    <string>127.0.0.1:11434</string>
    <key>OLLAMA_MODELS</key>
    <string>${OLLAMA_HOME}/.ollama/models</string>
    <key>OLLAMA_FLASH_ATTENTION</key>
    <string>1</string>
    <key>OLLAMA_KV_CACHE_TYPE</key>
    <string>q8_0</string>
    <key>OLLAMA_MAX_LOADED_MODELS</key>
    <string>1</string>
    <key>OLLAMA_KEEP_ALIVE</key>
    <string>30m</string>
    <key>OLLAMA_NUM_PARALLEL</key>
    <string>${num_parallel}</string>
    <key>OLLAMA_CONTEXT_LENGTH</key>
    <string>${ctx_len}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/ollama.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/ollama.err.log</string>
</dict>
</plist>"

  if sudo_write_unit_if_changed "${plist_path}" "${plist_content}" || ! macos_launchd_is_running "com.lan-ai-stack.ollama"; then
    macos_launchd_bootstrap_and_kickstart "com.lan-ai-stack.ollama" "${plist_path}"
  fi

  wait_for_ollama_ready

  echo "==> Ensuring Ollama model '${ollama_model}' is pulled (parallel=${num_parallel}, ctx=${ctx_len})..."
  os_run_as_user "${OLLAMA_USER}" /tmp env OLLAMA_HOST="127.0.0.1:11434" "${ollama_bin}" pull "${ollama_model}"
}

os_configure_docker_access_for_hermes() {
  local sandbox_mode="$1"
  HERMES_DOCKER_HOST=""
  if [[ "${sandbox_mode}" != "2" ]]; then
    return 0
  fi

  local sock
  sock="$(macos_detect_docker_socket)"
  if [[ -z "${sock}" ]]; then
    echo "Warning: Sandbox Mode 2 selected, but no Docker socket was detected (OrbStack/Colima/Docker Desktop)." >&2
    return 0
  fi

  HERMES_DOCKER_HOST="unix://${sock}"
  # Grant scoped macOS ACL traversal to parent dirs and rw ONLY on the Docker socket (idempotent)
  local cur_dir
  cur_dir="$(dirname "${sock}")"
  while [[ "${cur_dir}" != "/" && "${cur_dir}" != "." ]]; do
    if ! ls -led "${cur_dir}" 2>/dev/null | grep -q "user:${HERMES_USER} allow search"; then
      sudo chmod +a "user:${HERMES_USER} allow search" "${cur_dir}" 2>/dev/null || true
    fi
    cur_dir="$(dirname "${cur_dir}")"
  done
  if ! ls -le "${sock}" 2>/dev/null | grep -q "user:${HERMES_USER} allow read,write"; then
    sudo chmod +a "user:${HERMES_USER} allow read,write" "${sock}" 2>/dev/null || true
  fi
}

os_setup_hermes_service_template() {
  local sandbox_mode="$1"
  local launcher="/usr/local/sbin/lan-ai-hermes-launch.sh"
  local launcher_content="#!/usr/bin/env bash
set -euo pipefail

PROFILE=\"\${1:?Usage: \$0 <profile>}\"
rm -f \"${HERMES_HOME}/.hermes/profiles/\${PROFILE}/gateway.pid\"

for _ in \$(seq 1 30); do
  if /usr/bin/curl -sf -o /dev/null http://127.0.0.1:11434/api/tags; then
    break
  fi
  sleep 1
done

exec \"${HERMES_HOME}/.local/bin/hermes\" -p \"\${PROFILE}\" gateway run"

  sudo_write_file_if_changed "${launcher}" "${launcher_content}" "0755" || true
}

os_start_hermes_profile() {
  local p_user="$1"
  local label="com.lan-ai-stack.hermes.${p_user}"
  local plist_path="${LAUNCHD_DIR}/${label}.plist"
  local docker_env_xml=""
  if [[ -n "${HERMES_DOCKER_HOST}" ]]; then
    docker_env_xml="    <key>DOCKER_HOST</key>
    <string>${HERMES_DOCKER_HOST}</string>"
  fi

  sudo touch "${LOG_DIR}/hermes-${p_user}.out.log" "${LOG_DIR}/hermes-${p_user}.err.log"
  sudo chown "${HERMES_USER}:${HERMES_USER}" "${LOG_DIR}/hermes-${p_user}.out.log" "${LOG_DIR}/hermes-${p_user}.err.log"

  local plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>UserName</key>
  <string>${HERMES_USER}</string>
  <key>GroupName</key>
  <string>${HERMES_USER}</string>
  <key>WorkingDirectory</key>
  <string>${HERMES_HOME}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/sbin/lan-ai-hermes-launch.sh</string>
    <string>${p_user}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>${HERMES_HOME}</string>
    <key>PATH</key>
    <string>$(os_service_path "${HERMES_HOME}/.local/bin")</string>
${docker_env_xml}
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/hermes-${p_user}.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/hermes-${p_user}.err.log</string>
</dict>
</plist>"

  sudo_write_unit_if_changed "${plist_path}" "${plist_content}" || true
  macos_launchd_bootstrap_and_kickstart "${label}" "${plist_path}"
}

os_setup_webui_service() {
  local webui_venv="$1" webui_data_dir="$2"
  local launcher="/usr/local/sbin/lan-ai-open-webui-launch.sh"
  local launcher_content="#!/usr/bin/env bash
set -euo pipefail

# Parse EnvironmentFile literally (preserves semicolons in OPENAI_API_BASE_URLS / CORS_ALLOW_ORIGIN)
while IFS= read -r line || [[ -n \"\${line}\" ]]; do
  [[ -z \"\${line}\" || \"\${line}\" == \\#* ]] && continue
  key=\"\${line%%=*}\"
  val=\"\${line#*=}\"
  export \"\${key}=\${val}\"
done < \"${WEBUI_ENV_FILE}\"

export HOME=\"${WEBUI_HOME}\"
export DATA_DIR=\"${webui_data_dir}\"
export PATH=\"${webui_venv}/bin:$(os_service_path)\"
exec \"${webui_venv}/bin/open-webui\" serve --host 127.0.0.1 --port \"${WEBUI_INTERNAL_PORT}\""

  sudo_write_file_if_changed "${launcher}" "${launcher_content}" "0755" || true

  sudo touch "${LOG_DIR}/open-webui.out.log" "${LOG_DIR}/open-webui.err.log"
  sudo chown "${WEBUI_USER}:${WEBUI_USER}" "${LOG_DIR}/open-webui.out.log" "${LOG_DIR}/open-webui.err.log"

  local label="com.lan-ai-stack.open-webui"
  local plist_path="${LAUNCHD_DIR}/${label}.plist"
  local plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>UserName</key>
  <string>${WEBUI_USER}</string>
  <key>GroupName</key>
  <string>${WEBUI_USER}</string>
  <key>WorkingDirectory</key>
  <string>${WEBUI_HOME}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${launcher}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/open-webui.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/open-webui.err.log</string>
</dict>
</plist>"

  sudo_write_unit_if_changed "${plist_path}" "${plist_content}" || true
  macos_launchd_bootstrap_and_kickstart "${label}" "${plist_path}"
}

os_deploy_nginx_lan() {
  local lan_ip="$1" host_short="$2"
  local nginx_bin
  nginx_bin="$(macos_nginx_bin)"

  # Stop any user-level Homebrew nginx to prevent port 8080/80/443 conflicts
  brew services stop nginx >/dev/null 2>&1 || true

  local nginx_site_content
  nginx_site_content="$(render_nginx_site_config "${lan_ip}" "${host_short}")"
  sudo_write_file_if_changed "${NGINX_MACOS_SITE}" "${nginx_site_content}" "0644" || true

  local mime_types="${BREW_PREFIX}/etc/nginx/mime.types"
  local mime_include=""
  if [[ -f "${mime_types}" ]]; then
    mime_include="    include ${mime_types};"
  fi

  local nginx_main_content="user nobody;
worker_processes auto;
pid /var/run/lan-ai-nginx.pid;
error_log ${LOG_DIR}/nginx.err.log warn;

events {
    worker_connections 1024;
}

http {
${mime_include}
    default_type application/octet-stream;
    access_log ${LOG_DIR}/nginx.access.log;
    sendfile on;
    keepalive_timeout 65;

    include ${NGINX_MACOS_SITE};
}"

  sudo_write_file_if_changed "${NGINX_MACOS_CONF}" "${nginx_main_content}" "0644" || true
  sudo "${nginx_bin}" -c "${NGINX_MACOS_CONF}" -t

  local label="com.lan-ai-stack.nginx"
  local plist_path="${LAUNCHD_DIR}/${label}.plist"
  local plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${nginx_bin}</string>
    <string>-c</string>
    <string>${NGINX_MACOS_CONF}</string>
    <string>-g</string>
    <string>daemon off;</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/nginx.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/nginx.err.log</string>
</dict>
</plist>"

  sudo_write_unit_if_changed "${plist_path}" "${plist_content}" || true
  macos_launchd_bootstrap_and_kickstart "${label}" "${plist_path}"
}

os_configure_power_management() {
  local idle_suspend_mins="$1"
  echo "==> [6/7] Configuring macOS power management (activity-aware caffeinate + pmset idle sleep)..."

  local label="com.lan-ai-stack.idle-watchdog"
  local plist_path="${LAUNCHD_DIR}/${label}.plist"

  if [[ "${idle_suspend_mins}" -gt 0 ]]; then
    local post_unload_sec
    post_unload_sec="$(compute_post_unload_sec "${idle_suspend_mins}")"

    local idle_script_content="#!/usr/bin/env bash
set -euo pipefail

STAMP_FILE=\"/var/run/lan-ai-idle.stamp\"
IDLE_TIMEOUT_SEC=${post_unload_sec}
NCPU=\$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
LOAD_THRESHOLD=\$(awk -v c=\"\${NCPU}\" 'BEGIN { printf \"%.2f\", c * 0.40 }')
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
  # Prevent macOS sleep until past the next 2-minute watchdog tick
  /usr/bin/caffeinate -i -t 150 >/dev/null 2>&1 &
  exit 0
}

# 1. Active or memory-resident Ollama models
if /usr/bin/curl -sf http://127.0.0.1:11434/api/ps | grep -q '\"name\"'; then
  mark_active \"Ollama model loaded in memory\"
fi

# 2. 1-minute CPU load >= LOAD_THRESHOLD
LOAD_1M=\$(sysctl -n vm.loadavg 2>/dev/null | awk '{print \$2}')
if [[ -n \"\${LOAD_1M}\" ]] && awk -v l=\"\${LOAD_1M}\" -v t=\"\${LOAD_THRESHOLD}\" 'BEGIN { exit (l >= t ? 0 : 1) }'; then
  mark_active \"1m CPU load \${LOAD_1M} >= \${LOAD_THRESHOLD}\"
fi

# 3. Established SSH connections
if /usr/sbin/lsof -nP -iTCP:22 -sTCP:ESTABLISHED 2>/dev/null | grep -q ESTABLISHED; then
  mark_active \"Active SSH connection on port 22\"
fi

# 4. Recent local keyboard/mouse activity (HIDIdleTime < 300s)
HID_NS=\$(/usr/sbin/ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {print \$NF; exit}')
if [[ -n \"\${HID_NS}\" ]]; then
  HID_SEC=\$(( HID_NS / 1000000000 ))
  if [[ \"\${HID_SEC}\" -lt 300 ]]; then
    mark_active \"Local HID active (idle \${HID_SEC}s < 300s)\"
  fi
fi

LAST_ACTIVE=\$(cat \"\${STAMP_FILE}\" 2>/dev/null || echo \"\${NOW}\")
ELAPSED=\$(( NOW - LAST_ACTIVE ))

if [[ \"\${ELAPSED}\" -ge \"\${IDLE_TIMEOUT_SEC}\" ]]; then
  # Evict any Ollama models prior to sleep as a safety measure
  for m in \$(/usr/bin/curl -sf http://127.0.0.1:11434/api/ps | /usr/bin/python3 -c 'import sys, json; print(\" \".join(x[\"name\"] for x in json.load(sys.stdin).get(\"models\", [])))' 2>/dev/null); do
    /usr/bin/curl -sf http://127.0.0.1:11434/api/generate -d \"{\\\"model\\\":\\\"\${m}\\\",\\\"keep_alive\\\":0}\" >/dev/null || true
  done
  logger -t lan-ai-idle \"Idle threshold reached (\${ELAPSED}s >= \${IDLE_TIMEOUT_SEC}s); putting Mac to sleep\"
  echo \"\${NOW}\" > \"\${STAMP_FILE}\"
  /usr/bin/pmset sleepnow
fi"

    sudo_write_file_if_changed "/usr/local/sbin/lan-ai-idle-check.sh" "${idle_script_content}" "0755" || true

    local plist_content="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/sbin/lan-ai-idle-check.sh</string>
  </array>
  <key>StartInterval</key>
  <integer>120</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/idle-watchdog.out.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/idle-watchdog.err.log</string>
</dict>
</plist>"

    sudo_write_unit_if_changed "${plist_path}" "${plist_content}" || true
    macos_launchd_bootstrap_and_kickstart "${label}" "${plist_path}"
  else
    macos_launchd_bootout "${label}"
    sudo rm -f "${plist_path}"
  fi
}

os_hermes_is_active() {
  local p_user="$1"
  macos_launchd_is_running "com.lan-ai-stack.hermes.${p_user}"
}

os_hermes_status_label() {
  local p_user="$1"
  if macos_launchd_is_running "com.lan-ai-stack.hermes.${p_user}"; then
    echo "running"
  else
    echo "stopped"
  fi
}

os_idle_timer_status() {
  if sudo launchctl print "system/com.lan-ai-stack.idle-watchdog" >/dev/null 2>&1; then
    echo "active"
  else
    echo "disabled"
  fi
}

os_hermes_failure_hint() {
  echo "Check failing Hermes logs in: ${LOG_DIR}/hermes-*.err.log"
}

# ------------------------------------------------------------------------------
# Operational & Diagnostic Script Adapters (macOS)
# ------------------------------------------------------------------------------
os_port_listeners() {
  local port="$1"
  (sudo lsof -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null || true)     | awk 'NR>1 {addr=($NF=="(LISTEN)" ? $(NF-1) : $NF); sub(/->.*/, "", addr); print addr}'
}

os_list_web_port_notes() {
  local port
  for port in 80 443; do
    (sudo lsof -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null || true)       | awk 'NR>1 {addr=($NF=="(LISTEN)" ? $(NF-1) : $NF); print "NOTE: another service listens on " addr}'
  done
}

os_list_stack_ports() {
  sudo lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -E ':(11434|864[0-9]|8080|80|443)\b' || true
}

os_list_web_ports() {
  sudo lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -E ':(80|443)\b' || true
}

os_list_hermes_ports() {
  sudo lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -E '127\.0\.0\.1:864' || true
}

os_lan_nginx_config_paths() {
  printf '%s\n%s\n' "${NGINX_MACOS_SITE}" "${NGINX_MACOS_CONF}"
}

os_nginx_dump_config() {
  local nginx_bin
  nginx_bin="$(macos_nginx_bin)"
  sudo "${nginx_bin}" -c "${NGINX_MACOS_CONF}" -T 2>/dev/null | grep -nE '^[[:space:]]*(# configuration file|include |server_name |listen )'
}

os_user_info() {
  local u="$1"
  local shell_val home_val
  shell_val="$(dscl . -read "/Users/${u}" UserShell 2>/dev/null | awk '{print $2}')"
  home_val="$(dscl . -read "/Users/${u}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
  echo "  Shell: ${shell_val} | Home: ${home_val}"
}

os_user_home() {
  local u="$1"
  dscl . -read "/Users/${u}" NFSHomeDirectory 2>/dev/null | awk '{print $2}'
}

os_webui_troubleshoot_proc() {
  local pid
  pid="$(sudo launchctl print system/com.lan-ai-stack.open-webui 2>/dev/null | awk '/pid =/{print $3; exit}' || true)"
  echo "MainPID: ${pid:-none}"
  if [[ -n "${pid}" ]]; then
    sudo lsof -nP -a -p "${pid}" -iTCP 2>/dev/null || true
    echo "--- Recent open-webui.err.log ---"
    sudo tail -n 30 "${LOG_DIR}/open-webui.err.log" 2>/dev/null || true
    echo "(For call-stack sampling on macOS, run: sudo sample ${pid} 3)"
  fi
}

os_copy_preserve() {
  local src="$1" dst="$2"
  sudo cp -p "${src}" "${dst}"
}

os_webui_is_active() {
  macos_launchd_is_running "com.lan-ai-stack.open-webui"
}

os_webui_stop_hint() {
  echo "sudo launchctl bootout system/com.lan-ai-stack.open-webui"
}

os_webui_stop() {
  macos_launchd_bootout "com.lan-ai-stack.open-webui"
}

os_webui_start() {
  local plist_path="${LAUNCHD_DIR}/com.lan-ai-stack.open-webui.plist"
  if ! sudo test -f "${plist_path}"; then
    echo "Error: ${plist_path} not found. Run ./deploy-lan-ai-stack.sh first." >&2
    exit 1
  fi
  macos_launchd_bootstrap_and_kickstart "com.lan-ai-stack.open-webui" "${plist_path}"
}

os_webui_tail_logs() {
  sudo tail -n 50 -f "${LOG_DIR}/open-webui.err.log" "${LOG_DIR}/open-webui.out.log"
}

os_idle_delay_check() {
  echo "=== macOS Power & Sleep Settings (pmset) ==="
  pmset -g custom 2>/dev/null || pmset -g

  echo ""
  echo "=== Local HID Idle Time (IOHIDSystem) ==="
  local hid_ns hid_sec
  hid_ns="$(/usr/sbin/ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {print $NF; exit}')"
  if [[ -n "${hid_ns}" ]]; then
    hid_sec=$(( hid_ns / 1000000000 ))
    echo "HIDIdleTime: ${hid_sec}s (watchdog active threshold: < 300s)"
  else
    echo "HIDIdleTime: N/A"
  fi

  echo ""
  echo "=== Active Sleep Assertions / Inhibitors (pmset) ==="
  pmset -g assertions 2>/dev/null || true
}

os_idle_hint_set() {
  echo "==> Configuring macOS AC power settings (displaysleep=5m, blind system sleep disabled)..."
  sudo pmset -c displaysleep 5
  sudo pmset -c sleep 0
  echo "Updated AC power profile (battery profile untouched). Current settings:"
  pmset -g custom 2>/dev/null || pmset -g
}

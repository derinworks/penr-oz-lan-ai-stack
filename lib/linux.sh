#!/usr/bin/env bash
# ==============================================================================
# Linux (Ubuntu + systemd + apt + UFW) OS adapter for penr-oz-lan-ai-stack
# Preserves existing Linux deployment, hardening, and power-management behavior
# ==============================================================================

ROOT_GROUP="root"
SERVICE_MGR_NAME="systemd"
SYSTEMD_SYS_DIR="/etc/systemd/system"
NGINX_SITE_AVAIL="/etc/nginx/sites-available/lan-ai-stack.conf"
NGINX_SITE_ENABLED="/etc/nginx/sites-enabled/lan-ai-stack.conf"
NGINX_CONFD_FILE="/etc/nginx/conf.d/lan-ai-stack.conf"

HOST_SETUP_PROMPT="Configure host apt prerequisites and UFW firewall rules? (y/N): "
LAN_IP_PROMPT="Ubuntu LAN IP for Nginx HTTPS reverse proxy"
LAN_SUBNET_PROMPT="LAN Subnet CIDR for UFW firewall"

os_openssl_bin() {
  echo "openssl"
}

os_service_path() {
  local extra="${1:-}"
  if [[ -n "${extra}" ]]; then
    echo "${extra}:/usr/local/bin:/usr/bin:/bin"
  else
    echo "/usr/local/bin:/usr/bin:/bin"
  fi
}

os_run_as_user() {
  local svc_user="$1" workdir="$2"
  shift 2
  sudo -u "${svc_user}" -H env -C "${workdir}" "$@"
}

os_ensure_service_user() {
  local svc_user="$1" svc_home="$2"
  if ! id -u "${svc_user}" >/dev/null 2>&1; then
    sudo useradd --system --create-home --home-dir "${svc_home}" --shell /usr/sbin/nologin --user-group "${svc_user}"
  fi
  sudo mkdir -p "${svc_home}"
  sudo chown -R "${svc_user}:${svc_user}" "${svc_home}"
  sudo chmod 0750 "${svc_home}"
}

os_cleanup_runtime() {
  echo "==> Cleaning runtime state (stopping services, clearing PIDs, resetting failed units)..."
  sudo systemctl stop nginx open-webui.service 'hermes-profile@*.service' ollama.service lan-ai-idle-suspend.timer 2>/dev/null || true
  sudo rm -f "${HERMES_HOME}"/.hermes/profiles/*/gateway.pid /run/lan-ai-idle.stamp
  sudo systemctl reset-failed
}

os_cleanup_full_reset() {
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
}

os_detect_network_defaults() {
  DEFAULT_IFACE=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)
  if [[ -z "${DEFAULT_IFACE}" ]]; then
    DEFAULT_IFACE=$(ip -o link show up 2>/dev/null | awk -F': ' '$2 != "lo" {print $2; exit}')
  fi
  DEFAULT_LAN_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  DEFAULT_SUBNET=$(ip -o -f inet addr show dev "${DEFAULT_IFACE:-eth0}" 2>/dev/null | awk '{print $4}' | head -n1)
}

os_close_lan_exposure() {
  local prev_iface="$1" prev_ip="$2" prev_subnet="$3"
  echo "==> Localhost mode: removing LAN-facing Nginx site and web firewall rules..."
  sudo rm -f "${NGINX_SITE_ENABLED}" "${NGINX_SITE_AVAIL}" "${NGINX_CONFD_FILE}"
  if systemctl is-active --quiet nginx 2>/dev/null; then
    # restart (not reload) so established LAN connections are dropped too
    sudo systemctl restart nginx || sudo systemctl stop nginx
  fi
  if command -v ufw >/dev/null 2>&1 && [[ -n "${prev_iface}" && -n "${prev_ip}" && -n "${prev_subnet}" ]]; then
    local port
    for port in 443 80; do
      sudo ufw delete allow in on "${prev_iface}" from "${prev_subnet}" to "${prev_ip}" port "${port}" proto tcp || true
    done
  fi
}

os_install_host_prereqs_and_firewall() {
  local run_host_setup="$1" exposure_mode="$2" sandbox_mode="$3" lan_iface="$4" lan_ip="$5" lan_subnet="$6"

  if [[ "${run_host_setup}" =~ ^[Yy]$ ]]; then
    echo "==> [1/7] Installing host prerequisites, Nginx, and configuring UFW firewall..."
    sudo apt-get update -qq
    local host_pkgs=(curl git tar xz-utils python3-dev build-essential openssl ufw zstd)
    [[ "${exposure_mode}" == "lan" ]] && host_pkgs+=(nginx)
    sudo apt-get install -y -qq "${host_pkgs[@]}"

    sudo ufw default deny incoming
    sudo ufw default allow outgoing
    if [[ -n "${lan_subnet}" ]]; then
      # SSH is host administration, not part of the stack: keep it so nobody is locked out
      sudo ufw allow from "${lan_subnet}" to any port 22 proto tcp
      if [[ "${exposure_mode}" == "lan" ]]; then
        sudo ufw allow in on "${lan_iface}" from "${lan_subnet}" to "${lan_ip}" port 443 proto tcp
        sudo ufw allow in on "${lan_iface}" from "${lan_subnet}" to "${lan_ip}" port 80 proto tcp
        sudo ufw delete allow in on "${lan_iface}" from "${lan_subnet}" to "${lan_ip}" port 3000 proto tcp 2>/dev/null || true
      fi
    fi
    sudo ufw --force enable
  else
    echo "==> [1/7] Skipping full apt/UFW setup (ensuring required packages are installed)..."
    if [[ "${exposure_mode}" == "lan" ]] && ! command -v nginx >/dev/null 2>&1; then
      sudo apt-get update -qq && sudo apt-get install -y -qq nginx
    fi
  fi

  # Ensure Docker Engine is available when Option 2 (Air-Gapped Docker Sandbox) is selected
  if [[ "${sandbox_mode}" == "2" ]]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "==> Installing docker.io for Hermes air-gapped code sandbox..."
      sudo apt-get update -qq && sudo apt-get install -y -qq docker.io
    fi
    sudo systemctl enable --now docker
  fi
}

os_compute_ollama_budget() {
  local model_choice="$1" user_count="$2"
  # Compute VRAM-safe concurrency & context budget for 16 GB GPU + 32 GB RAM
  if [[ "${model_choice}" == "2" ]]; then
    if [[ "${user_count}" -le 1 ]]; then
      OLLAMA_NUM_PARALLEL=1
      OLLAMA_CONTEXT_LENGTH=16384
    else
      OLLAMA_NUM_PARALLEL=2
      OLLAMA_CONTEXT_LENGTH=8192
    fi
  elif [[ "${model_choice}" == "3" ]]; then
    OLLAMA_NUM_PARALLEL=$(( user_count > 2 ? 2 : user_count ))
    OLLAMA_CONTEXT_LENGTH=16384
  else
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
  fi
}

os_print_ollama_logs() {
  sudo journalctl -u ollama.service -n 25 --no-pager
}

os_install_and_configure_ollama() {
  local ollama_model="$1" num_parallel="$2" ctx_len="$3"

  echo "==> [2/7] Installing and tuning Ollama for ${ollama_model} (${USER_COUNT} user(s))..."
  if ! command -v ollama >/dev/null 2>&1; then
    curl -fsSL https://ollama.com/install.sh | sh
  fi

  local ollama_override_content="[Service]
Environment=\"OLLAMA_HOST=127.0.0.1:11434\"
Environment=\"OLLAMA_FLASH_ATTENTION=1\"
Environment=\"OLLAMA_KV_CACHE_TYPE=q8_0\"
Environment=\"OLLAMA_MAX_LOADED_MODELS=1\"
Environment=\"OLLAMA_KEEP_ALIVE=30m\"
Environment=\"OLLAMA_NUM_PARALLEL=${num_parallel}\"
Environment=\"OLLAMA_CONTEXT_LENGTH=${ctx_len}\""

  if sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/ollama.service.d/override.conf" "${ollama_override_content}"; then
    sudo systemctl daemon-reload
    sudo systemctl enable ollama.service
    sudo systemctl restart ollama.service
  else
    sudo systemctl enable --now ollama.service
  fi

  wait_for_ollama_ready

  echo "==> Ensuring Ollama model '${ollama_model}' is pulled (parallel=${num_parallel}, ctx=${ctx_len})..."
  os_run_as_user "${OLLAMA_USER}" /tmp ollama pull "${ollama_model}"
}

os_configure_docker_access_for_hermes() {
  local sandbox_mode="$1"
  HERMES_DOCKER_HOST=""
  if [[ "${sandbox_mode}" == "2" ]] && getent group docker >/dev/null 2>&1; then
    sudo usermod -aG docker "${HERMES_USER}"
  fi
}

os_setup_hermes_service_template() {
  local sandbox_mode="$1"
  local docker_rw_path=""
  if [[ "${sandbox_mode}" == "2" ]]; then
    docker_rw_path=" -/var/run/docker.sock"
  fi

  local hermes_template_content="[Unit]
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
ReadWritePaths=${HERMES_HOME}${docker_rw_path}
MemoryMax=2G

[Install]
WantedBy=multi-user.target"

  if sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/hermes-profile@.service" "${hermes_template_content}"; then
    sudo systemctl daemon-reload
  fi
}

os_start_hermes_profile() {
  local p_user="$1"
  sudo systemctl enable "hermes-profile@${p_user}.service"
  sudo systemctl restart --no-block "hermes-profile@${p_user}.service"
}

os_setup_webui_service() {
  local webui_venv="$1" webui_data_dir="$2"
  local webui_unit_content="[Unit]
Description=Open WebUI Loopback Backend
After=network-online.target

[Service]
Type=simple
User=${WEBUI_USER}
Group=${WEBUI_USER}
WorkingDirectory=${WEBUI_HOME}
EnvironmentFile=${WEBUI_ENV_FILE}
Environment=\"HOME=${WEBUI_HOME}\"
Environment=\"PATH=${webui_venv}/bin:/usr/local/bin:/usr/bin:/bin\"
Environment=\"DATA_DIR=${webui_data_dir}\"
ExecStart=${webui_venv}/bin/open-webui serve --host 127.0.0.1 --port ${WEBUI_INTERNAL_PORT}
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

  sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/open-webui.service" "${webui_unit_content}" || true
  sudo systemctl daemon-reload
  sudo systemctl enable --now open-webui.service
  sudo systemctl restart open-webui.service
}

os_deploy_nginx_lan() {
  local lan_ip="$1" host_short="$2"
  local nginx_site_content
  nginx_site_content="$(render_nginx_site_config "${lan_ip}" "${host_short}")"

  # Disable any default wildcard site in both sites-enabled and conf.d
  sudo find /etc/nginx/sites-enabled/ -maxdepth 1 ! -name 'lan-ai-stack.conf' -type l -delete 2>/dev/null || true
  if sudo test -f /etc/nginx/conf.d/default.conf; then
    sudo mv /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.disabled
  fi

  # Deploy to sites-enabled if nginx.conf includes it; otherwise deploy to conf.d
  if sudo grep -q 'sites-enabled' /etc/nginx/nginx.conf 2>/dev/null; then
    sudo rm -f "${NGINX_CONFD_FILE}"
    sudo_write_unit_if_changed "${NGINX_SITE_AVAIL}" "${nginx_site_content}" || true
    sudo ln -sfn "${NGINX_SITE_AVAIL}" "${NGINX_SITE_ENABLED}"
  else
    sudo rm -f "${NGINX_SITE_ENABLED}" "${NGINX_SITE_AVAIL}"
    sudo_write_unit_if_changed "${NGINX_CONFD_FILE}" "${nginx_site_content}" || true
  fi

  sudo nginx -t
  sudo systemctl enable --now nginx
  sudo systemctl reload nginx
}

os_configure_power_management() {
  local idle_suspend_mins="$1"
  echo "==> [6/7] Configuring power management (pre-sleep VRAM unload + activity-aware idle suspend)..."

  # 7a. Pre-sleep VRAM eviction hook (keeps ollama.service alive while freeing all GPU memory)
  local sleep_unit_content="[Unit]
Description=Unload Ollama models from VRAM before sleep
Before=sleep.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'for m in \$(curl -sf http://127.0.0.1:11434/api/ps | python3 -c \"import sys, json; print(\\\" \\\".join(x[\\\"name\\\"] for x in json.load(sys.stdin).get(\\\"models\\\", [])))\" 2>/dev/null); do curl -sf http://127.0.0.1:11434/api/generate -d \"{\\\"model\\\":\\\"\$m\\\",\\\"keep_alive\\\":0}\" >/dev/null || true; done'

[Install]
WantedBy=sleep.target"

  sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-stack-sleep.service" "${sleep_unit_content}" || true
  sudo systemctl daemon-reload
  sudo systemctl enable lan-ai-stack-sleep.service

  # 7b. Activity-aware idle auto-suspend
  if [[ "${idle_suspend_mins}" -gt 0 ]]; then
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

    local post_unload_sec
    post_unload_sec="$(compute_post_unload_sec "${idle_suspend_mins}")"

    local idle_script_content="#!/usr/bin/env bash
set -euo pipefail

STAMP_FILE=\"/run/lan-ai-idle.stamp\"
IDLE_TIMEOUT_SEC=${post_unload_sec}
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

    sudo_write_unit_if_changed "/usr/local/sbin/lan-ai-idle-check.sh" "${idle_script_content}" || true
    sudo chmod 0755 "/usr/local/sbin/lan-ai-idle-check.sh"

    local wake_reset_content='#!/bin/sh
if [ "$1" = "post" ]; then
  date +%s > /run/lan-ai-idle.stamp
fi'
    sudo_write_unit_if_changed "/lib/systemd/system-sleep/lan-ai-idle-reset" "${wake_reset_content}" || true
    sudo chmod 0755 "/lib/systemd/system-sleep/lan-ai-idle-reset"

    local idle_svc_content="[Unit]
Description=Suspend host when AI stack, network, and local sessions are idle

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/lan-ai-idle-check.sh"

    local idle_timer_content="[Unit]
Description=Check system and AI stack idleness every 2 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target"

    sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.service" "${idle_svc_content}" || true
    sudo_write_unit_if_changed "${SYSTEMD_SYS_DIR}/lan-ai-idle-suspend.timer" "${idle_timer_content}" || true
    sudo systemctl daemon-reload
    sudo systemctl enable --now lan-ai-idle-suspend.timer
  else
    sudo systemctl disable --now lan-ai-idle-suspend.timer 2>/dev/null || true
  fi
}

os_hermes_is_active() {
  local p_user="$1"
  sudo systemctl is-active --quiet "hermes-profile@${p_user}.service"
}

os_hermes_status_label() {
  local p_user="$1"
  sudo systemctl is-active "hermes-profile@${p_user}.service" || true
}

os_idle_timer_status() {
  systemctl is-active lan-ai-idle-suspend.timer 2>/dev/null || echo "disabled"
}

os_hermes_failure_hint() {
  echo "Check failing Hermes logs with: sudo journalctl -u 'hermes-profile@*.service' -n 30 --no-pager"
}

# ------------------------------------------------------------------------------
# Operational & Diagnostic Script Adapters (Linux)
# ------------------------------------------------------------------------------
os_port_listeners() {
  local port="$1"
  ss -Hltn "( sport = :${port} )" | awk '{print $4}'
}

os_list_web_port_notes() {
  ss -Hltn '( sport = :80 or sport = :443 )' | awk '{print "NOTE: another service listens on " $4}'
}

os_list_stack_ports() {
  ss -tlnp | grep -E '11434|864|8080|:80\b|:443\b' || true
}

os_list_web_ports() {
  sudo ss -tlnp | grep -E ':80\b|:443\b' || true
}

os_list_hermes_ports() {
  ss -tlnp | grep 127.0.0.1:864 || true
}

os_lan_nginx_config_paths() {
  printf '%s\n%s\n' "${NGINX_SITE_ENABLED}" "${NGINX_CONFD_FILE}"
}

os_nginx_dump_config() {
  sudo nginx -T 2>/dev/null | grep -nE '^[[:space:]]*(# configuration file|include |server_name |listen )'
}

os_user_info() {
  local u="$1"
  getent passwd "$u" | awk -F: '{print "  Shell: " $7 " | Home: " $6}'
}

os_user_home() {
  local u="$1"
  getent passwd "$u" | cut -d: -f6
}

os_webui_troubleshoot_proc() {
  local pid
  pid=$(systemctl show -p MainPID --value open-webui.service)
  echo "MainPID: ${pid}"
  sudo ss -tp state syn-sent,established | grep "pid=${pid}," || true
  sudo timeout 3 strace -f -p "${pid}" -e trace=network,openat,futex 2>&1 | head -n 30 || true
}

os_copy_preserve() {
  local src="$1" dst="$2"
  sudo cp -a "${src}" "${dst}"
}

os_webui_is_active() {
  systemctl is-active --quiet open-webui.service 2>/dev/null
}

os_webui_stop_hint() {
  echo "sudo systemctl stop open-webui.service"
}

os_webui_stop() {
  sudo systemctl stop open-webui.service
}

os_webui_start() {
  sudo systemctl start open-webui.service
}

os_webui_tail_logs() {
  sudo journalctl -u open-webui.service -n 50 -f
}

os_idle_delay_check() {
  echo "=== GNOME Power & Idle Settings ==="
  gsettings get org.gnome.desktop.session idle-delay
  gsettings get org.gnome.desktop.screensaver lock-enabled
  gsettings get org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type

  echo "=== Active Session IdleHint ==="
  local sid
  for sid in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
    loginctl show-session "${sid}" -p Id -p Name -p Class -p State -p IdleHint -p IdleSinceHint | tr '\n' ' '
    echo ""
  done

  echo "=== Active Block Inhibitors ==="
  systemd-inhibit --list --mode=block 2>/dev/null || true
}

os_idle_hint_set() {
  gsettings set org.gnome.desktop.session idle-delay 300
  gsettings set org.gnome.desktop.screensaver lock-enabled false
  gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing'
}

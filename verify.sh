#!/usr/bin/env bash
set -euo pipefail
MODE=$(sudo sed -n 's/^EXPOSURE_MODE=//p' /etc/lan-ai-stack/stack.conf)

if [[ "${MODE}" == "localhost" ]]; then
  FAIL=0
  # Ollama, Open WebUI and every Hermes profile must listen on loopback only
  for port in 11434 8080 $(sudo cut -d: -f2 /etc/lan-ai-stack/users.registry); do
    ADDRS=$(ss -Hltn "( sport = :${port} )" | awk '{print $4}')
    if [[ -z "${ADDRS}" ]]; then
      echo "FAIL: nothing listening on port ${port}"; FAIL=1
    elif grep -qvE '^(127\.0\.0\.1|\[::1\]):' <<<"${ADDRS}"; then
      echo "FAIL: port ${port} is exposed:" ${ADDRS}; FAIL=1
    else
      echo "OK: port ${port} is loopback only"
    fi
  done
  for f in /etc/nginx/sites-enabled/lan-ai-stack.conf /etc/nginx/conf.d/lan-ai-stack.conf; do
    if [[ -e "$f" ]]; then echo "FAIL: LAN proxy config still present: $f"; FAIL=1; fi
  done
  # Not opened by this stack in localhost mode, but worth knowing about
  ss -Hltn '( sport = :80 or sport = :443 )' | awk '{print "NOTE: another service listens on " $4}'
  exit "${FAIL}"
fi

LAN_IP=$(sudo grep '^LAN_IP=' /etc/lan-ai-stack/stack.conf | cut -d= -f2)
ss -tlnp | grep -E '11434|864|8080|:80\b|:443\b'
sudo -u openwebui-svc test -r /etc/lan-ai-stack/tls/webui.key || echo "OK: openwebui-svc cannot read TLS private key"
curl -kIL "http://${LAN_IP}" | grep -E 'HTTP/|Location:'
sudo ss -tlnp | grep -E ':80\b|:443\b'



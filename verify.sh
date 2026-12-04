#!/usr/bin/env bash
set -euo pipefail
LAN_IP=$(sudo grep '^LAN_IP=' /etc/lan-ai-stack/stack.conf | cut -d= -f2)
ss -tlnp | grep -E '11434|864|8080|:80\b|:443\b'
sudo -u openwebui-svc test -r /etc/lan-ai-stack/tls/webui.key || echo "OK: openwebui-svc cannot read TLS private key"
curl -kIL "http://${LAN_IP}" | grep -E 'HTTP/|Location:'
sudo ss -tlnp | grep -E ':80\b|:443\b'



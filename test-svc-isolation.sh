#!/usr/bin/env bash
set -euo pipefail
for u in ollama hermes-svc openwebui-svc; do
  echo "=== User: $u ==="
  getent passwd "$u" | awk -F: '{print "  Shell: " $7 " | Home: " $6}'
  sudo -l -U "$u" 2>&1 | sed 's/^/  Sudo:  /'
done

echo "=== Cross-Access & Secret Isolation Check ==="
OLLAMA_HOME=$(getent passwd ollama | cut -d: -f6)
for actor in ollama hermes-svc openwebui-svc; do
  for target in "$OLLAMA_HOME" /var/lib/hermes-svc /var/lib/openwebui-svc /etc/lan-ai-stack/users.registry /etc/lan-ai-stack/webui.env; do
    [[ "$actor" == "ollama" && "$target" == "$OLLAMA_HOME" ]] && continue
    [[ "$actor" == "hermes-svc" && "$target" == "/var/lib/hermes-svc" ]] && continue
    [[ "$actor" == "openwebui-svc" && ( "$target" == "/var/lib/openwebui-svc" || "$target" == "/etc/lan-ai-stack/webui.env" ) ]] && continue

    if sudo -u "$actor" test -r "$target" 2>/dev/null; then
      echo "  [WARN] $actor CAN read $target"
    else
      echo "  [OK]   $actor blocked from $target"
    fi
  done
done


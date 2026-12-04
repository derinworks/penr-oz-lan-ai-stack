#!/usr/bin/env bash
set -euo pipefail
sudo awk -F':' '{printf "User: %-12s | URL: http://127.0.0.1:%s/v1 | Key: %s\n", $1, $2, $3}' /etc/lan-ai-stack/users.registry
ss -tlnp | grep 127.0.0.1:864

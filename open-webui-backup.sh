#!/usr/bin/env bash
set -euo pipefail

# Stop open-webui.service before backing up so SQLite WAL state is flushed cleanly
if systemctl is-active --quiet open-webui.service 2>/dev/null; then
  echo "Error: open-webui.service is still running. Stop it first (sudo systemctl stop open-webui.service) so SQLite WAL writes are flushed." >&2
  exit 1
fi

sudo cp -a /var/lib/openwebui-svc/data/webui.db "/var/lib/openwebui-svc/data/webui.db.bak.$(date +%F-%H%M)"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

sudo systemctl stop open-webui.service
"${SCRIPT_DIR}/open-webui-backup.sh"
sudo -u openwebui-svc -H env -C /var/lib/openwebui-svc \
  /usr/local/bin/uv --no-config pip install --upgrade \
  --python /var/lib/openwebui-svc/.venvs/open-webui/bin/python open-webui
sudo systemctl start open-webui.service
sudo journalctl -u open-webui.service -n 50 -f

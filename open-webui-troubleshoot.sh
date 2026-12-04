#!/usr/bin/env bash
set -euo pipefail
sudo -u openwebui-svc -H env -C /var/lib/openwebui-svc /var/lib/openwebui-svc/.venvs/open-webui/bin/python -c '
import sqlite3
con = sqlite3.connect("/var/lib/openwebui-svc/data/webui.db", timeout=5)
print("Integrity:", con.execute("PRAGMA integrity_check;").fetchone()[0])
con.close()
'
PID=$(systemctl show -p MainPID --value open-webui.service)
echo "MainPID: ${PID}"
sudo ss -tp state syn-sent,established | grep "pid=${PID}," || true
sudo timeout 3 strace -f -p "${PID}" -e trace=network,openat,futex 2>&1 | head -n 30 || true

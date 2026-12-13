#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

os_run_as_user "${WEBUI_USER}" "${WEBUI_HOME}" "${WEBUI_HOME}/.venvs/open-webui/bin/python" -c '
import sqlite3
con = sqlite3.connect("/var/lib/openwebui-svc/data/webui.db", timeout=5)
print("Integrity:", con.execute("PRAGMA integrity_check;").fetchone()[0])
con.close()
'
os_webui_troubleshoot_proc

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
load_os_lib "${SCRIPT_DIR}"

sudo awk -F':' '{printf "User: %-12s | URL: http://127.0.0.1:%s/v1 | Key: %s\n", $1, $2, $3}' "${USERS_REGISTRY}"
os_list_hermes_ports

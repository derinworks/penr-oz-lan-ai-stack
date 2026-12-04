#!/usr/bin/env bash
set -euo pipefail
sudo nginx -T 2>/dev/null | grep -nE '^\s*(# configuration file|include |server_name |listen )'

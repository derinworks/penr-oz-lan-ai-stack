#!/usr/bin/env bash
set -euo pipefail
echo "=== GNOME Power & Idle Settings ==="
gsettings get org.gnome.desktop.session idle-delay
gsettings get org.gnome.desktop.screensaver lock-enabled
gsettings get org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type

echo "=== Active Session IdleHint ==="
for sid in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
  loginctl show-session "$sid" -p Id -p Name -p Class -p State -p IdleHint -p IdleSinceHint | tr '\n' ' '; echo ""
done

echo "=== Active Block Inhibitors ==="
systemd-inhibit --list --mode=block 2>/dev/null || true

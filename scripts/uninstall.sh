#!/bin/bash
# Undo scripts/install.sh: stop the monitor and the wallpaper and remove them from login.
# Leaves this folder alone; delete it yourself if you want it gone.
set -euo pipefail
AGENTS="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
DOMAIN="gui/$(id -u)"
NO_LAUNCHCTL="${WMMD_NO_LAUNCHCTL:-0}"
for label in local.whats-my-mac-doing.wallpaper local.whats-my-mac-doing; do
  if [[ "$NO_LAUNCHCTL" == 1 ]]; then echo "would run: launchctl bootout $DOMAIN/$label"
  elif launchctl print "$DOMAIN/$label" >/dev/null 2>&1; then launchctl bootout "$DOMAIN/$label" && echo "stopped $label"; fi
  [[ -f "$AGENTS/$label.plist" ]] && rm -f "$AGENTS/$label.plist" && echo "removed $AGENTS/$label.plist"
done
echo "Uninstalled. Your normal wallpaper is back."

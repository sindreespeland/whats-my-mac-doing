#!/bin/bash
# Remove the launch agent: stops the collector it runs and deletes the plist.
# Same test switches as install: LAUNCH_AGENTS_DIR, JARVIS_NO_LAUNCHCTL=1, --dry-run.
set -euo pipefail
LABEL="local.jarvis-monitor"
AGENTS="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
PLIST="$AGENTS/$LABEL.plist"
DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1
NO_LAUNCHCTL="${JARVIS_NO_LAUNCHCTL:-$DRY}"
DOMAIN="gui/$(id -u)"

run() {
  if [[ "$NO_LAUNCHCTL" == 1 || $DRY == 1 ]]; then echo "would run: $*"; else "$@"; fi
}

if [[ "$NO_LAUNCHCTL" == 1 ]] || launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  run launchctl bootout "$DOMAIN/$LABEL"
else
  echo "The launch agent is not loaded."
fi
if [[ -f "$PLIST" ]]; then
  if [[ $DRY == 1 ]]; then echo "would remove $PLIST"; else rm -f "$PLIST"; echo "Removed $PLIST"; fi
else
  echo "No plist at $PLIST."
fi

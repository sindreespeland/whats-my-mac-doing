#!/bin/bash
# Install a launch agent so the collector starts at login and restarts if it crashes.
#
#   scripts/install-launch-agent.sh            install and start it now
#   scripts/install-launch-agent.sh --dry-run  print the plist and the commands, change nothing
#
# For testing: LAUNCH_AGENTS_DIR=/some/dir JARVIS_NO_LAUNCHCTL=1 writes the plist there and
# prints the launchctl commands instead of running them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="local.jarvis-monitor"
PORT="${JARVIS_PORT:-4777}"
AGENTS="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
PLIST="$AGENTS/$LABEL.plist"
LOG="$HOME/Library/Logs/jarvis-monitor.log"
DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1
NO_LAUNCHCTL="${JARVIS_NO_LAUNCHCTL:-$DRY}"
DOMAIN="gui/$(id -u)"

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }

plist_body() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$(xml_escape "$ROOT/bin/jarvis-monitor")</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>JARVIS_PORT</key><string>$PORT</string>
    <key>JARVIS_WEB</key><string>$(xml_escape "$ROOT/web")</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Standard</string>
  <key>Nice</key><integer>5</integer>
  <key>LowPriorityIO</key><true/>
  <key>StandardOutPath</key><string>$(xml_escape "$LOG")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LOG")</string>
</dict>
</plist>
PLIST
}

run() {
  if [[ "$NO_LAUNCHCTL" == 1 ]]; then echo "would run: $*"; else "$@"; fi
}

if [[ $DRY == 1 ]]; then
  echo "Would write $PLIST:"
  plist_body
else
  [[ -x "$ROOT/bin/jarvis-monitor" ]] || "$ROOT/scripts/build.sh"
  # A collector started by hand would hold the port; stop it first.
  [[ "$NO_LAUNCHCTL" == 1 ]] || "$ROOT/scripts/stop.sh" >/dev/null 2>&1 || true
  mkdir -p "$AGENTS" "$(dirname "$LOG")"
  plist_body >"$PLIST.tmp"
  plutil -lint "$PLIST.tmp" >/dev/null
  mv "$PLIST.tmp" "$PLIST"
  echo "Wrote $PLIST"
fi

# Replace any earlier version of the agent, then load it.
if [[ "$NO_LAUNCHCTL" == 1 ]] || launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  run launchctl bootout "$DOMAIN/$LABEL"
fi
run launchctl bootstrap "$DOMAIN" "$PLIST"
if [[ "$NO_LAUNCHCTL" != 1 ]]; then
  echo "Installed. The collector now starts at login: http://127.0.0.1:$PORT"
fi

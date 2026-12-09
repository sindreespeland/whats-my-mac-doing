#!/bin/bash
# One-command setup: build, then start the monitor and the live wallpaper now and at every login.
#
#   scripts/install.sh                         this Mac's monitor + wallpaper
#   scripts/install.sh --no-wallpaper          just the monitor (the page at http://127.0.0.1:4777)
#   scripts/install.sh --wallpaper-from HOST   wallpaper showing another Mac's monitor (over Tailscale)
#   scripts/install.sh --dry-run               show what would happen, change nothing
#
# No admin rights needed. Run it again any time; it replaces its own earlier setup.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${WMMD_PORT:-4777}"
AGENTS="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
LOGS="$HOME/Library/Logs"
DOMAIN="gui/$(id -u)"
COLLECTOR=local.whats-my-mac-doing
WALL=local.whats-my-mac-doing.wallpaper
WANT_COLLECTOR=1 WANT_WALL=1 DRY=0 WALL_URL="http://127.0.0.1:$PORT/wall"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-wallpaper) WANT_WALL=0 ;;
    --wallpaper-from) WANT_COLLECTOR=0; WALL_URL="http://${2:?--wallpaper-from needs a host}:$PORT/wall"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done
NO_LAUNCHCTL="${WMMD_NO_LAUNCHCTL:-$DRY}"

say() { printf '\033[36m▸\033[0m %s\n' "$*"; }
run() { if [[ "$NO_LAUNCHCTL" == 1 ]]; then echo "  would run: $*"; else "$@"; fi; }
xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }

# 1. The basics
if [[ "$(uname -m)" != arm64 ]]; then
  echo "This needs an Apple Silicon Mac (M1 or newer)." >&2; exit 1
fi
if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  say "Apple's command line tools are missing. A macOS window will offer to install them."
  xcode-select --install 2>/dev/null || true
  echo "  When that install finishes, run scripts/install.sh again."
  exit 1
fi

# 2. Build
if [[ $DRY == 1 ]]; then say "would build bin/whats-my-mac-doing and the wallpaper app"
else say "Building (about a minute the first time)…"; "$ROOT/scripts/build.sh" >/dev/null; fi

# 3. Launch agents
plist() {  # label, program args..., env (as KEY=VALUE pairs after --env)
  local label="$1"; shift
  local args="" envs="" in_env=0
  for a in "$@"; do
    if [[ "$a" == --env ]]; then in_env=1; continue; fi
    if [[ $in_env == 1 ]]; then envs+="    <key>${a%%=*}</key><string>$(xml "${a#*=}")</string>"$'\n'
    else args+="    <string>$(xml "$a")</string>"$'\n'; fi
  done
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
$args  </array>
  <key>EnvironmentVariables</key>
  <dict>
$envs  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>$([[ $label == "$WALL" ]] && echo Interactive || echo Standard)</string>
  <key>StandardOutPath</key><string>$(xml "$LOGS/$label.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$LOGS/$label.log")</string>
</dict>
</plist>
PLIST
}

install_agent() {  # label, plist body on stdin
  local label="$1" file="$AGENTS/$1.plist"
  if [[ $DRY == 1 ]]; then echo "  would write $file:"; sed 's/^/    /'; else
    mkdir -p "$AGENTS" "$LOGS"
    cat >"$file.tmp"; plutil -lint "$file.tmp" >/dev/null; mv "$file.tmp" "$file"
  fi
  if [[ "$NO_LAUNCHCTL" == 1 ]] || launchctl print "$DOMAIN/$label" >/dev/null 2>&1; then
    run launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
  fi
  run launchctl bootstrap "$DOMAIN" "$file"
}

if [[ $WANT_COLLECTOR == 1 ]]; then
  # A copy started by hand would hold the port.
  [[ "$NO_LAUNCHCTL" == 1 ]] || "$ROOT/scripts/stop.sh" >/dev/null 2>&1 || true
  say "Starting the monitor (now and at every login)"
  plist "$COLLECTOR" "$ROOT/bin/whats-my-mac-doing" --env "WMMD_PORT=$PORT" "WMMD_WEB=$ROOT/web" | install_agent "$COLLECTOR"
fi
if [[ $WANT_WALL == 1 ]]; then
  say "Starting the live wallpaper (now and at every login)"
  plist "$WALL" "$ROOT/bin/whats-my-mac-doing-wallpaper" "$WALL_URL" | install_agent "$WALL"
fi

# 4. Check it answers
if [[ "$NO_LAUNCHCTL" != 1 && $WANT_COLLECTOR == 1 ]]; then
  for _ in $(seq 1 20); do curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1 && break; sleep 0.5; done
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then
    say "Done. Dashboard: http://127.0.0.1:$PORT   (Safari → File → Add to Dock makes it an app)"
  else
    echo "The monitor did not answer. Its log: $LOGS/$COLLECTOR.log" >&2; exit 1
  fi
elif [[ "$NO_LAUNCHCTL" != 1 ]]; then
  say "Done. The wallpaper shows $WALL_URL"
fi
[[ $WANT_WALL == 1 && "$NO_LAUNCHCTL" != 1 ]] && say "Your desktop is now live. Undo everything with scripts/uninstall.sh"
exit 0

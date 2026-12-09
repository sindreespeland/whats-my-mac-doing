#!/bin/bash
# Start the collector in the background (if it is not already running) and print the URL.
# Builds the binary first when it is missing or older than the sources.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${WMMD_PORT:-4777}"
RUN="$ROOT/.run"
PIDFILE="$RUN/collector.pid"
LOG="${WMMD_LOG:-$HOME/Library/Logs/whats-my-mac-doing.log}"
LABEL="local.whats-my-mac-doing"
mkdir -p "$RUN" "$(dirname "$LOG")"

if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  echo "The launch agent ($LABEL) manages the collector. Open http://127.0.0.1:$PORT"
  exit 0
fi

if [[ -f "$PIDFILE" ]] && pid=$(cat "$PIDFILE") && ps -p "$pid" -o command= 2>/dev/null | grep -q "bin/whats-my-mac-doing"; then
  echo "Already running (pid $pid): http://127.0.0.1:$PORT"
  exit 0
fi

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "Port $PORT is in use by another program:" >&2
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >&2
  exit 1
fi

if [[ ! -x "$ROOT/bin/whats-my-mac-doing" ]] || [[ -n "$(find "$ROOT/Sources" -newer "$ROOT/bin/whats-my-mac-doing" -name '*.swift' 2>/dev/null)" ]]; then
  "$ROOT/scripts/build.sh"
fi

# nohup + a subshell detaches it from this terminal; it keeps running after the shell closes.
( WMMD_PORT="$PORT" WMMD_WEB="$ROOT/web" nohup "$ROOT/bin/whats-my-mac-doing" >>"$LOG" 2>&1 & echo $! >"$PIDFILE" )
pid=$(cat "$PIDFILE")
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then
    echo "Running (pid $pid): http://127.0.0.1:$PORT"
    echo "Log: $LOG"
    exit 0
  fi
  sleep 0.3
done
echo "Started pid $pid but it is not answering on port $PORT. Last log lines:" >&2
tail -n 5 "$LOG" >&2
exit 1

#!/bin/bash
# Stop a collector started with scripts/start.sh. Touches only the process in our pid file,
# and only if it really is bin/whats-my-mac-doing.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIDFILE="$ROOT/.run/collector.pid"
LABEL="local.whats-my-mac-doing"

if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  echo "The launch agent ($LABEL) runs the collector and would restart it."
  echo "To stop it for good: scripts/uninstall-launch-agent.sh"
  echo "To stop it until next login: launchctl bootout gui/$(id -u)/$LABEL"
  exit 1
fi

if [[ ! -f "$PIDFILE" ]]; then
  echo "Not running (no pid file)."
  exit 0
fi
pid=$(cat "$PIDFILE")
if ! ps -p "$pid" -o command= 2>/dev/null | grep -q "bin/whats-my-mac-doing"; then
  echo "Not running (pid $pid is gone or is something else)."
  rm -f "$PIDFILE"
  exit 0
fi
kill "$pid"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  ps -p "$pid" >/dev/null 2>&1 || { rm -f "$PIDFILE"; echo "Stopped (pid $pid)."; exit 0; }
  sleep 0.2
done
echo "pid $pid did not exit after SIGTERM; leaving it alone." >&2
exit 1

#!/bin/bash
# Pull the latest version and restart what is installed. Page-only changes reach open pages
# and the wallpaper by themselves; this is for code changes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
git pull --ff-only
"$ROOT/scripts/build.sh" >/dev/null
for label in local.whats-my-mac-doing local.whats-my-mac-doing.wallpaper; do
  launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 && launchctl kickstart -k "gui/$(id -u)/$label" && echo "restarted $label"
done
echo "Up to date."

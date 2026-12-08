#!/bin/bash
# Compile the collector into bin/jarvis-monitor. Needs only the Swift command line tools.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p bin
swiftc -O -swift-version 5 \
  -framework IOKit -framework Network \
  Sources/*.swift -o bin/jarvis-monitor.tmp
mv bin/jarvis-monitor.tmp bin/jarvis-monitor
echo "built bin/jarvis-monitor"

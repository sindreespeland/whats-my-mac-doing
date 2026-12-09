#!/bin/bash
# Compile the collector and the wallpaper app into bin/. Needs only Apple's command line tools.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p bin
swiftc -O -swift-version 5 -framework IOKit -framework Network \
  Sources/*.swift -o bin/whats-my-mac-doing.tmp
mv bin/whats-my-mac-doing.tmp bin/whats-my-mac-doing
swiftc -O -swift-version 5 -framework AppKit -framework WebKit \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker wallpaper/Info.plist \
  wallpaper/main.swift -o bin/whats-my-mac-doing-wallpaper.tmp
mv bin/whats-my-mac-doing-wallpaper.tmp bin/whats-my-mac-doing-wallpaper
echo "built bin/whats-my-mac-doing and bin/whats-my-mac-doing-wallpaper"

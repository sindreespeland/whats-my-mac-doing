---
name: install-on-this-mac
description: Install, update, check or remove whats-my-mac-doing (the live system monitor and live wallpaper) on the Mac this repo is cloned on, or set this Mac up to show another Mac's monitor. Use when the user asks to install, set up, update, uninstall or fix it.
---

# Install whats-my-mac-doing on this Mac

Everything runs as the user; never use `sudo`. Run commands from the repo root.

## 1. Check the basics

- `uname -m` must print `arm64`. On an Intel Mac, stop and tell the user it needs Apple Silicon.
- `xcode-select -p` must succeed. If not, run `xcode-select --install`, tell the user to click
  **Install** in the macOS window that appears, wait until `xcode-select -p` succeeds, then go on.

## 2. Pick the setup

Ask only if the user's request doesn't make it clear. The default is the first one.

| The user wants | Run |
| --- | --- |
| This Mac's own monitor and live wallpaper (default) | `scripts/install.sh` |
| Only the dashboard, no wallpaper | `scripts/install.sh --no-wallpaper` |
| A wallpaper showing another Mac's monitor (over Tailscale) | `scripts/install.sh --wallpaper-from <host>` |

For `--wallpaper-from`, first check `curl -s -m 5 http://<host>:4777/api/health`. If it does not
answer `ok`, the other Mac must list this Mac's Tailscale IP in its `remote-peers.conf` (see
section 5, done on that Mac). Find this Mac's IP with
`/Applications/Tailscale.app/Contents/MacOS/Tailscale ip -4`.

`scripts/install.sh --dry-run` shows what it would do without changing anything.

## 3. Install and check

Run the chosen command; the first build takes about a minute. Then check:

- `curl -s http://127.0.0.1:4777/api/health` returns `{"ok":true,...}` (skip for `--wallpaper-from`)
- `launchctl list | grep whats-my-mac-doing` lists the monitor and, if installed, the wallpaper
- logs: `~/Library/Logs/local.whats-my-mac-doing.log` and `…wallpaper.log`

Tell the user: the dashboard is at http://127.0.0.1:4777 (Safari → File → Add to Dock makes it an
app), the wallpaper is live now, both start at login, and `scripts/uninstall.sh` removes everything.

## 4. Update or remove

- Latest version: `scripts/update.sh` (pulls, rebuilds, restarts what is installed).
- Remove: `scripts/uninstall.sh`. The repo folder stays; the user can delete it.

## 5. Let another Mac view this one

Only when the user asks: every listed device can see this Mac's full process list, including
command lines. Copy `remote-peers.example.conf` to `remote-peers.conf`, add the other Mac's
Tailscale IP (from `Tailscale status`), then restart the monitor:
`launchctl kickstart -k gui/$(id -u)/local.whats-my-mac-doing`. Never commit `remote-peers.conf`.

## If something is wrong

- Port 4777 already taken: `WMMD_PORT=4800 scripts/install.sh` and use that port everywhere.
- Wallpaper is black or says the collector is not running: check the health URL and the monitor log.
- Chip temperature shows no reading: macOS changed the private sensor interface; everything else
  still works.
- Do not stop other processes to free resources; this tool only observes.

# whats-my-mac-doing

Your Mac is warm. The fan is humming. Activity Monitor shrugs.
**This tells you who did it.**

## What you see

- **CPU, memory, GPU and chip temperature**: live gauges and five-minute graphs, updated every second.
- **The culprits, grouped the way you think:** each Claude Code session, Docker and its VM, every app with all its helpers, every dev server with its children. Open a group to see its members.
- **Click a gauge** (Chip too) to rank everything from worst to least.
- **A straight answer on heat:** *Normal*, *Warm* or *Hot*, taken from macOS itself, plus what's causing it.
- **A live wallpaper:** four quiet round gauges in the middle of your desktop. Every ten seconds the next one lights up (CPU, memory, GPU, chip) with its graph and top five. Fits a MacBook and a super-ultrawide alike.

It costs about 1% of one core, needs no admin rights, and nothing leaves your Mac unless you let it.

## Install on any Apple Silicon Mac

```sh
git clone https://github.com/sindreespeland/whats-my-mac-doing.git
cd whats-my-mac-doing
scripts/install.sh
```

Or just ask your coding agent to *install whats-my-mac-doing*; the repo tells it how.

That's it. The dashboard is at **http://127.0.0.1:4777** (in Safari, File → Add to Dock turns it into an app), and your desktop is now live. Both start by themselves at every login. No admin password needed. If Apple's developer tools are missing, macOS offers to install them; run the script again afterwards.

| Want to… | Run |
| --- | --- |
| just the dashboard, no wallpaper | `scripts/install.sh --no-wallpaper` |
| get the latest version | `scripts/update.sh` |
| remove everything | `scripts/uninstall.sh` |
| check the numbers against `top`, `vm_stat` and `ioreg` | `python3 scripts/crosscheck.py` |

## Peek from another Mac

On this Mac, copy `remote-peers.example.conf` to `remote-peers.conf`, add the other Mac's Tailscale IP, and run `scripts/update.sh`. On the other Mac, open `http://<this-mac>:4777`, or make it your wallpaper with `scripts/install.sh --wallpaper-from <this-mac>`. Devices that aren't listed can't get in.

Want the nerdy details (where every number comes from, how grouping works, what it can't see)? Read [docs/how-it-works.md](docs/how-it-works.md).

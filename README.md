# whats-my-mac-doing

Your Mac is warm. The fan is humming. Activity Monitor shrugs.
**This tells you who did it.**

## What you see

- **CPU, memory, GPU and chip temperature**: live gauges and five-minute graphs, updated every second.
- **The culprits, grouped the way you think:** each Claude Code session, Docker and its VM, every app with all its helpers, every dev server with its children. Open a group to see its members.
- **Click a gauge** to rank everything from worst to least.
- **A straight answer on heat:** *Normal*, *Warm* or *Hot*, taken from macOS itself, plus what's causing it.

It costs about 1% of one core, needs no admin rights, and nothing leaves your Mac unless you let it.

## Run it on any Apple Silicon Mac

```sh
xcode-select --install       # once, if Apple's command line tools are missing
git clone git@github.com:sindreespeland/whats-my-mac-doing.git
cd whats-my-mac-doing
scripts/start.sh             # builds, starts, prints the link
```

Open **http://127.0.0.1:4777**. In Safari, File → Add to Dock turns it into an app.

| Want to… | Run |
| --- | --- |
| stop it | `scripts/stop.sh` |
| start it at every login | `scripts/install-launch-agent.sh` |
| undo that | `scripts/uninstall-launch-agent.sh` |
| check the numbers against `top`, `vm_stat` and `ioreg` | `python3 scripts/crosscheck.py` |

## Peek from another Mac

Put that Mac's Tailscale IP in `remote-peers.conf`, then run `scripts/stop.sh && scripts/start.sh`. Open `http://<this-mac>:4777` over there. Devices that aren't listed can't get in.

Want the nerdy details (where every number comes from, how grouping works, what it can't see)? Read [docs/how-it-works.md](docs/how-it-works.md).

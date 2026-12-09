# whats-my-mac-doing

A live system monitor for Apple Silicon Macs: a small Swift collector (`Sources/`) samples CPU,
memory, GPU and chip temperature once a second and serves a dashboard on http://127.0.0.1:4777
(`web/`). `wallpaper/` is a tiny AppKit app that shows the dashboard as a live desktop wallpaper.

**Installing, updating or removing it on this Mac:** follow
[.claude/skills/install-on-this-mac/SKILL.md](.claude/skills/install-on-this-mac/SKILL.md).

Working on the code:

- Build with `scripts/build.sh`; restart with `launchctl kickstart -k gui/$(id -u)/local.whats-my-mac-doing`
  (and `…wallpaper`). Changes in `web/` need no rebuild: open pages and the wallpaper reload themselves.
- Check numbers against macOS's own tools with `python3 scripts/crosscheck.py`.
- The wallpaper page (`web/wall.*`, served at `/wall`) must stay cheap: no animations or
  transitions. It is always on screen.
- No admin rights, no `sudo`, nothing that stops other processes. `remote-peers.conf` is personal
  and stays out of git.
- How the numbers and grouping work: `docs/how-it-works.md`.

# How it works

The details behind the short README: where every number comes from, how processes are grouped, and what it cannot see.

## Where the numbers come from

Nothing needs admin rights, and nothing spawns `ioreg` or `powermetrics`.

| Number | Source |
| --- | --- |
| CPU total and per core | `host_processor_info` tick counters, difference between samples |
| Core kinds (6 super, 12 performance) | `cluster-type` of each CPU in the device tree, named by `hw.perflevelN.name` |
| Memory used, wired, compressed, cached | `host_statistics64` (same counters as `vm_stat`); used = app + wired + compressed, as in Activity Monitor |
| Swap | `sysctl vm.swapusage` |
| Memory pressure | `kern.memorystatus_level` (the free percentage `memory_pressure` prints); state from `kern.memorystatus_vm_pressure_level` |
| GPU utilisation, renderer, tiler, GPU memory | `PerformanceStatistics` on the `IOAccelerator` registry entry, read through IOKit |
| GPU per process | `accumulatedGPUTime` in each `AGXDeviceUserClient`'s `AppUsage`, summed per pid, difference over elapsed time |
| CPU and memory per process (yours) | `proc_pid_rusage`: CPU time and `ri_phys_footprint`, the number Activity Monitor calls Memory |
| CPU per process (other users, e.g. root) | `/bin/ps` every 2 seconds (it is setuid root, so it may read them) |
| Names, command lines, folders | `sysctl KERN_PROCARGS2`, `proc_pidpath`, `PROC_PIDVNODEPATHINFO` |
| Chip temperature | the hottest of the `PMU tdie*` / `PMU tdev*` HID temperature sensors (private IOKit calls, no admin rights) |
| GPU power (watts) | the `GPU Energy` counter in IOReport's "Energy Model" group (private `libIOReport`) |
| Warm / slowing down | `ProcessInfo.thermalState`: macOS's own verdict on whether it has started slowing the chip to cool it |

The list shows every number as a share of the whole, like the gauges, so the rows add up to the
gauge above them: CPU as a share of all 18 cores, memory as a size plus its share of the 64 GB,
GPU as a share of GPU time. The CPU tooltip gives the Activity Monitor style figure (100% = one
full core). The sum of the CPU column falls a little short of the gauge, mostly because
kernel_task cannot be read without admin rights.

Per-process work (the process table, GPU clients, `ps`) only runs while a page is open or for
20 seconds after a call to `/api/snapshot`. Machine totals are sampled always, so the graphs
have five minutes of history when a page opens.

The page itself is built to stay cheap: graphs redraw once a second, and nothing animates
permanently (a constant animation keeps the browser rendering every frame, which showed up as
about 75% of a core and 35% GPU in Chrome). In a headless browser the page costs about 6% of one
core, against 78% for the first version.

Measured cost of the collector on this Mac: 0.05% of one core with no page open; about 1% of one core with a page
open (0.5% the collector, 0.5% the `ps` helper); about 14 MB of memory. Its own row in the list
counts the `ps` helper too.

## The warmth panel

The gauge shows the hottest chip sensor on a 20–110 °C scale. The verdict comes first from macOS's
thermal state: "Warm, cooling harder" (fair) and "Hot, slowing down to cool" (serious or
critical). While macOS reports no slowdown, it says "Normal", or "Hot, within limits" from 95 °C.
70–90 °C under sustained load is ordinary for this chip. "Load" names what is busiest on the GPU
(20% or more) and the CPU (half a core or more) over the last ten seconds, naming the process
itself when one process does most of a group's work.

Not included: CPU power in watts (no readable counter found on this chip yet) and fan speed.

## How processes are grouped

In order, first match wins:

1. Each **Claude Code** session (`claude`) is a group, with its MCP servers and other helpers,
   labelled by the session's folder.
2. A shell a Claude session started (a Bash tool command) is its own group, named after the
   oldest command in it ("uv run uvicorn app.main:app :8400"). So a dev server Claude started is
   one group, linked back to the session.
3. A command typed in a terminal (the non-shell child of a shell, `login`, `sshd-session` or
   `tmux`) is its own group with its children: one dev server = one group. Shells stay with
   their terminal.
4. Anything in **Docker.app** or named `com.docker.*` is **Docker**, including the
   Virtualization framework VM (found via macOS's "responsible process" link).
5. Processes started by launchd follow their responsible process (XPC services join their app),
   except plain command-line programs, which would otherwise be credited to the terminal they
   were first started from.
6. App bundles group by their outermost `.app` name (all Chrome helpers are Google Chrome).
7. WindowServer and kernel_task are their own rows; other daemons and agents that belong to
   macOS or other users are rolled into **macOS services**.

The rules live in `assignGroups` in `Sources/Processes.swift`.

## Known limits

- **GPU memory is a total only.** macOS does not report GPU memory per process, so the page
  shows none.
- **Processes owned by other users** (root and system accounts, about 280 here): their memory
  footprint needs admin rights and shows as `n/a`; the tooltip gives their resident size from
  `ps` instead. A group total with such members is marked `+`. Their CPU comes from `ps` and
  updates every 2 seconds, not every second.
- **kernel_task's CPU** is not readable at all without admin rights (`top` can, because it is
  setuid root). It shows as `n/a`.
- A process that starts between two samples shows 0% CPU for its first second.
- GPU utilisation is the driver's own figure; on Apple Silicon the GPU and CPU share memory, so
  "GPU memory in use" is part of the memory used above it (mostly under wired).
- The temperature sensors and the GPU energy counter are private macOS interfaces. If an update
  removes them, the panel says so and everything else keeps working.
- `responsibility_get_pid_responsible_for_pid` is a private libSystem call. If a future macOS
  removes it, grouping still works but XPC services fall into macOS services.

## Files

- `Sources/` the collector: `SystemStats.swift` (machine totals, GPU, core map), `Heat.swift`
  (temperatures, GPU watts, thermal state),
  `Processes.swift` (process table, `ps` helper, grouping), `Collector.swift` (sampling loop,
  history, JSON), `Server.swift` (HTTP and server-sent events), `main.swift`.
- `web/` the page: `index.html`, `style.css`, `app.js`, icon and manifest. No build step, no dependencies.
- `scripts/` build, start, stop, launch agent, cross-check.
- `remote-peers.conf` the Tailscale devices allowed to open the page remotely.

HTTP endpoints: `/` the page, `/events` the live stream (a `hello` event with history, then a
`frame` every second), `/api/snapshot` the latest frame as JSON, `/api/health`.

## Viewing from another Mac

The collector can also listen on the Mac's Tailscale address (never the home network or the
internet) and accept connections only from the Tailscale IPs listed in `remote-peers.conf`, a
local file that stays out of git (start from `remote-peers.example.conf`). Tailscale
authenticates peer addresses, so other devices on the tailnet are refused, including ones owned by
other people. On the other Mac, open `http://<mac-name>:4777`, or run
`scripts/install.sh --wallpaper-from <mac-name>` to make it that Mac's wallpaper. If Tailscale
starts after the collector, the collector binds within 30 seconds.

## The wallpaper

`bin/whats-my-mac-doing-wallpaper` (source in `wallpaper/`) is a small AppKit app that shows the
dashboard in wallpaper mode (`/wall`) in a borderless window one level below the desktop icons, on
every screen and every Space. It ignores clicks, has no Dock icon, reloads after sleep, and retries
every 10 seconds if the collector is not answering. When the Dock or menu bar changes size (opening
an app or restoring a minimized window does this), it only passes the new insets to the page; it
rebuilds its windows only when the screens themselves change. It also keeps drawing while covered
(WebKit would otherwise pause a covered page and redraw it late, which shows as a flash). It tells the page where the menu bar and Dock
are on each screen (`?t=&r=&b=&l=`), so nothing hides behind them.

Wallpaper mode drops the controls and cycles every ten seconds through CPU, memory, GPU and chip
heat, lighting up that panel and ranking the list by it ("Heating it most" ranks by share of CPU
plus share of GPU). The layout is a centered console: the four panels in one column with the list beside it, both
capped in width so they never stretch across the screen, on a MacBook and a super-ultrawide alike. There are no
animations or transitions: measured on this Mac, the wallpaper and its WebKit helpers use about 3%
of one core. Open pages reload by themselves when the files in `web/` change.

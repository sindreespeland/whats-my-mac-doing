#!/usr/bin/env python3
"""Compare the collector's numbers with macOS's own tools, sampled over the same seconds.

    python3 scripts/crosscheck.py            # against http://127.0.0.1:4777

Checks: total CPU and per-process CPU/memory against `top`; memory against `vm_stat`,
`sysctl vm.swapusage` and `memory_pressure -w 100` (a mode that only prints, never allocates);
GPU totals and per-process GPU against `ioreg`. Needs no admin rights and changes nothing.
"""
import json
import re
import subprocess
import sys
import threading
import time
import urllib.request

PORT = sys.argv[1] if len(sys.argv) > 1 else "4777"
URL = f"http://127.0.0.1:{PORT}/api/snapshot"
GB = 1024 ** 3


def snap():
    with urllib.request.urlopen(URL, timeout=5) as r:
        return json.load(r)


def sh(*cmd, timeout=30):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout


def parse_size(s):
    s = s.rstrip("+-")
    mult = {"K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "B": 1}.get(s[-1:], 1)
    try:
        return float(s[:-1] if s[-1:].isalpha() else s) * mult
    except ValueError:
        return None


def row(label, ours, theirs, unit="", tol=None):
    diff = ""
    if isinstance(ours, (int, float)) and isinstance(theirs, (int, float)):
        d = ours - theirs
        flag = "" if tol is None or abs(d) <= tol else "  <-- check"
        diff = f"{d:+.1f}{unit}{flag}"
    o = f"{ours:.1f}{unit}" if isinstance(ours, (int, float)) else str(ours)
    t = f"{theirs:.1f}{unit}" if isinstance(theirs, (int, float)) else str(theirs)
    print(f"  {label:<38} ours {o:>12}   theirs {t:>12}   {diff}")


def gpu_clients():
    out = sh("ioreg", "-c", "AGXDeviceUserClient", "-r", "-d", "1")
    per = {}
    for block in out.split("+-o ")[1:]:
        m = re.search(r'"IOUserClientCreator" = "pid (\d+), ([^"]*)"', block)
        if not m:
            continue
        pid = int(m.group(1))
        per[pid] = per.get(pid, 0) + sum(int(x) for x in re.findall(r'"accumulatedGPUTime"=(\d+)', block))
    return per, time.monotonic()


def main():
    snap()                      # wakes per-process sampling (it stays on for 20 s)
    time.sleep(3)
    print(f"Collector at {URL}\n")

    # --- CPU: top and the collector over the same 5 seconds -----------------------------
    top_out = {}

    def run_top():
        top_out["text"] = sh("top", "-l", "6", "-s", "1", "-n", "25", "-o", "cpu", "-stats", "pid,cpu,mem,command")

    ours = []
    t = threading.Thread(target=run_top)
    t.start()
    for _ in range(6):
        time.sleep(1)
        ours.append(snap())
    t.join()

    samples = top_out["text"].split("Processes:")[1:]
    totals, procs_top = [], {}
    for s in samples[1:]:       # top's first sample has no per-process deltas
        m = re.search(r"CPU usage: ([\d.]+)% user, ([\d.]+)% sys", s)
        if m:
            totals.append(float(m.group(1)) + float(m.group(2)))
        for line in s.splitlines():
            f = line.split()
            if len(f) >= 4 and f[0].isdigit() and re.fullmatch(r"[\d.]+", f[1]):
                procs_top.setdefault(int(f[0]), []).append((float(f[1]), parse_size(f[2]), " ".join(f[3:])))
    our_tot = [s["cpu"]["total"] for s in ours[1:]]
    print("CPU (mean over the same ~5 s)")
    row("total CPU, % of all cores", sum(our_tot) / len(our_tot), sum(totals) / max(1, len(totals)), "%", tol=4)

    our_cpu, our_mem = {}, {}
    for s in ours[1:]:
        for p in s["procs"]:
            our_cpu.setdefault(p[0], []).append(p[1])
            our_mem[p[0]] = p[2]
    names = ours[-1]["meta"]
    print("\nPer process: top's busiest, % of one core (top also uses one core = 100%)")
    ranked = sorted(procs_top.items(), key=lambda kv: -sum(x[0] for x in kv[1]) / len(kv[1]))[:12]
    for pid, vals in ranked:
        theirs = sum(v[0] for v in vals) / len(vals)
        mine = [v for v in our_cpu.get(pid, []) if v >= 0]
        label = f"{pid} {names.get(str(pid), [vals[0][2]])[0][:28]}"
        row(label, sum(mine) / len(mine) if mine else "n/a", theirs, "%", tol=max(3, theirs * 0.25))

    print("\nPer process memory: top's MEM column is the physical footprint")
    for pid, vals in sorted(procs_top.items(), key=lambda kv: -(kv[1][-1][1] or 0))[:10]:
        theirs = vals[-1][1]
        mine = our_mem.get(pid, -1)
        label = f"{pid} {names.get(str(pid), [vals[0][2]])[0][:28]}"
        row(label, mine / 2**20 if mine >= 0 else "n/a (not ours)", theirs / 2**20 if theirs else "?", " MB",
            tol=max(20, (theirs or 0) / 2**20 * 0.1))

    # --- Memory ---------------------------------------------------------------------------
    s = snap()
    vm = sh("vm_stat")
    page = int(re.search(r"page size of (\d+)", vm).group(1))
    pg = {k.strip(): int(v.strip().rstrip(".")) for k, v in re.findall(r"^([^:]+):\s+(\d+)\.?$", vm, re.M)}
    app = (pg["Anonymous pages"] - pg["Pages purgeable"]) * page
    wired = pg["Pages wired down"] * page
    comp = pg["Pages occupied by compressor"] * page
    cached = (pg["File-backed pages"] + pg["Pages purgeable"]) * page
    m = s["mem"]
    print("\nMemory (vm_stat, read right after the collector's sample)")
    row("app memory", m["app"] / GB, app / GB, " GB", tol=0.5)
    row("wired", m["wired"] / GB, wired / GB, " GB", tol=0.5)
    row("compressed", m["compressed"] / GB, comp / GB, " GB", tol=0.5)
    row("cached files", m["cached"] / GB, cached / GB, " GB", tol=0.5)
    row("used (app + wired + compressed)", m["used"] / GB, (app + wired + comp) / GB, " GB", tol=1)
    sw = sh("sysctl", "-n", "vm.swapusage")
    used = re.search(r"used = ([\d.]+)M", sw)
    row("swap used", m["swapUsed"] / GB, float(used.group(1)) / 1024 if used else "?", " GB", tol=0.2)
    mp = sh("/bin/bash", "-c", "( memory_pressure -w 100 & p=$!; sleep 2; kill $p 2>/dev/null ) 2>&1")
    free = re.search(r"System-wide memory free percentage: (\d+)%", mp)
    row("memory pressure (100 - free %)", m["pressure"], 100 - int(free.group(1)) if free else "?", "%", tol=3)

    # --- GPU ------------------------------------------------------------------------------
    print("\nGPU (ioreg)")
    g = snap()["gpu"]
    io = sh("ioreg", "-r", "-c", "IOAccelerator", "-d", "1")
    util = re.search(r'"Device Utilization %"=(\d+)', io)
    inuse = re.search(r'"In use system memory"=(\d+)', io)
    row("device utilization (instant)", g["util"], int(util.group(1)) if util else "?", "%", tol=10)
    row("GPU memory in use", g["memUsed"] / GB, int(inuse.group(1)) / GB if inuse else "?", " GB", tol=0.5)

    a, ta = gpu_clients()
    ours_gpu = []
    for _ in range(3):
        time.sleep(1)
        ours_gpu.append(snap())
    b, tb = gpu_clients()
    dt = (tb - ta) * 1e9
    theirs_gpu = {pid: (b[pid] - a.get(pid, 0)) / dt * 100 for pid in b if b[pid] > a.get(pid, 0)}
    acc = {}
    for s in ours_gpu:
        for p in s["procs"]:
            acc.setdefault(p[0], []).append(p[3])
    names = ours_gpu[-1]["meta"]
    print("  per process GPU over the same ~3 s:")
    for pid, v in sorted(theirs_gpu.items(), key=lambda kv: -kv[1])[:6]:
        mine = acc.get(pid, [0])
        row(f"{pid} {names.get(str(pid), ['?'])[0][:28]}", sum(mine) / len(mine), v, "%", tol=max(3, v * 0.2))

    # --- The monitor itself ---------------------------------------------------------------
    info_pid = None
    for p in ours[-1]["procs"]:
        if ours[-1]["meta"].get(str(p[0]), ["", ""])[1] == "whats-my-mac-doing":
            info_pid = p[0]
    if info_pid:
        print(f"\nThe monitor (pid {info_pid}) during this check: "
              f"{sum(max(0, p[1]) for s in ours[1:] for p in s['procs'] if p[0] == info_pid) / len(ours[1:]):.1f}% of one core")


if __name__ == "__main__":
    main()

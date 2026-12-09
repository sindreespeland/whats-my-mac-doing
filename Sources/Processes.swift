import Foundation
import Darwin

// The process table: who is running, what each one costs, and which group it belongs to.
//
// Readable without admin rights:
//   - every process's pid, parent, owner and name (sysctl KERN_PROC_ALL)
//   - for this user's processes: CPU time and physical footprint (proc_pid_rusage),
//     command line (KERN_PROCARGS2) and working directory (PROC_PIDVNODEPATHINFO)
//   - for other users' processes: CPU time and resident size only, via /bin/ps, which is
//     setuid root and so may read them. Their footprint stays unavailable.

private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t

/// macOS records a "responsible process" for each process (the app an XPC service works for,
/// or the app that launched a helper VM). It is a private but long-stable libSystem call.
private let responsibleFn: ResponsibleFn? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: ResponsibleFn.self)
}()

/// proc_pid_rusage reports CPU time in mach ticks (on Apple Silicon one tick is 125/3 ns).
private let ticksToNs: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return Double(tb.numer) / Double(tb.denom)
}()

private let home = NSHomeDirectory()

func abbreviateHome(_ path: String) -> String {
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

private let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "tcsh", "csh", "ksh", "nu"]
/// Processes whose non-shell children are "a command someone started": each becomes its own group.
private let terminalHosts: Set<String> = ["login", "sshd-session", "tmux", "screen", "script"]
private let interpreters: Set<String> = ["node", "python", "python3", "Python", "ruby", "perl", "bun", "deno", "java", "php", "tsx", "ts-node"]
private let launchers: Set<String> = ["npm", "pnpm", "npx", "yarn", "uv", "uvx", "pip", "poetry", "cargo", "go", "make", "bundle"]
private let flagsWithValue: Set<String> = ["--import", "-r", "--require", "--loader", "--env-file", "--dir", "-C", "--prefix",
                                           "--filter", "-F", "-W", "-X", "--cwd", "--config", "--inspect-port", "--project"]

/// Facts about a process that do not change while it lives. Keyed by pid + start time so a
/// reused pid gets fresh facts.
final class ProcStatic {
    let pid: Int32
    let start: UInt64
    let uid: UInt32
    let path: String
    let exe: String
    let argv: [String]?
    let name: String
    let cmd: String
    let user: String
    let isShell: Bool
    let isClaude: Bool
    let isInterp: Bool
    let isTerminalHost: Bool
    let appName: String?
    let resp: Int32
    var cwd: String?
    var cwdReadAt: Double = 0
    var metaSent = false

    init(pid: Int32, start: UInt64, uid: UInt32, comm: String, user: String, readArgs: Bool, argBuf: inout [CChar]) {
        self.pid = pid
        self.start = start
        self.uid = uid
        self.user = user

        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        path = n > 0 ? String(cString: pathBuf) : ""
        let base = path.isEmpty ? comm : baseName(path)
        exe = pid == 0 ? "kernel_task" : base

        argv = readArgs ? ProcStatic.readArgv(pid, &argBuf) : nil
        let shellName = exe.hasPrefix("-") ? String(exe.dropFirst()) : exe
        isShell = shells.contains(shellName)
        isClaude = exe == "claude"
        isInterp = interpreters.contains(exe) || exe.hasPrefix("python3.")
        isTerminalHost = terminalHosts.contains(exe)
        appName = ProcStatic.outermostApp(path)
        let r = responsibleFn?(pid) ?? -1
        resp = r

        if let argv = argv, !argv.isEmpty {
            var c = argv.joined(separator: " ")
            if c.count > 600 { c = String(c.prefix(600)) + "…" }
            cmd = c
        } else {
            cmd = path.isEmpty ? comm : path
        }
        let runsScript = isShell && (argv?.count ?? 0) > 1 && !(argv![1].hasPrefix("-"))
        name = ProcStatic.displayName(exe: exe, argv: argv, isApp: appName != nil, isInterp: isInterp || runsScript)
    }

    static func outermostApp(_ path: String) -> String? {
        guard let r = path.range(of: ".app/") else { return nil }
        let bundle = path[..<r.lowerBound]
        guard let slash = bundle.lastIndex(of: "/") else { return String(bundle) }
        return String(bundle[bundle.index(after: slash)...])
    }

    static func readArgv(_ pid: Int32, _ buf: inout [CChar]) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buf.count
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size && buf[i] != 0 { i += 1 }        // executable path
        while i < size && buf[i] == 0 { i += 1 }        // padding
        var out: [String] = []
        out.reserveCapacity(Int(argc))
        while i < size && out.count < Int(argc) {
            let startIdx = i
            while i < size && buf[i] != 0 { i += 1 }
            let s = buf[startIdx..<i].withUnsafeBufferPointer { p in
                String(decoding: UnsafeRawBufferPointer(p), as: UTF8.self)
            }
            out.append(s)
            i += 1
        }
        return out
    }

    private static func isPlainWord(_ s: String) -> Bool {
        guard let f = s.unicodeScalars.first, CharacterSet.letters.contains(f), s.count <= 24 else { return false }
        return s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._:-".unicodeScalars.contains($0) }
    }

    private static func port(in toks: ArraySlice<String>) -> String? {
        var it = toks.makeIterator()
        while let t = it.next() {
            if t == "--port" || t == "-p" || t == "--listen-port" {
                if let v = it.next(), Int(v) != nil { return v }
            } else if t.hasPrefix("--port=") {
                let v = String(t.dropFirst(7))
                if Int(v) != nil { return v }
            }
        }
        return nil
    }

    /// A short readable name. "node" tells you nothing; "next dev :3000" does.
    static func displayName(exe: String, argv: [String]?, isApp: Bool, isInterp: Bool) -> String {
        guard let argv = argv, !argv.isEmpty, !isApp else { return exe }
        // Programs like npm and next rewrite their own title ("npm run dev", "next-server (v16)").
        let title = argv[0].trimmingCharacters(in: .whitespaces)
        if !title.isEmpty, !title.hasPrefix("-"), !title.hasPrefix("/"), baseName(title) != exe,
           argv.count == 1 || title.contains(" ") {
            let t = title.count > 48 ? String(title.prefix(48)) + "…" : title
            return t + (port(in: argv.dropFirst()).map { " :\($0)" } ?? "")
        }
        guard argv.count > 1 else { return exe }
        let toks = argv.dropFirst()
        let portSuffix = port(in: toks).map { " :\($0)" } ?? ""
        let isLauncher = launchers.contains(exe)
        if !isInterp && !isLauncher {
            if let first = toks.first, isPlainWord(first) { return "\(exe) \(first)\(portSuffix)" }
            return exe + portSuffix
        }
        var words: [String] = []
        var i = toks.startIndex
        let limit = isLauncher ? 3 : 2
        while i < toks.endIndex && words.count < limit {
            let t = toks[i]
            if t == "-m", i + 1 < toks.endIndex { words.append(toks[i + 1]); i += 2; continue }
            if t == "-c" || t == "-e" || t == "--eval" {
                var code = i + 1 < toks.endIndex ? toks[i + 1] : ""
                if code.count > 32 { code = String(code.prefix(32)) + "…" }
                words.append("\(exe) \(t) \(code)")
                break
            }
            if t.hasPrefix("-") {
                i += flagsWithValue.contains(t) ? 2 : 1
                continue
            }
            var w = t
            if w.contains("/") { w = baseName(w) }
            if !w.isEmpty && w.count <= 40 { words.append(w) }
            i += 1
        }
        if words.isEmpty { return exe + portSuffix }
        let body = words.joined(separator: " ")
        return (isLauncher ? "\(exe) \(body)" : body) + portSuffix
    }
}

func readCwd(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let s = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw -> String in
        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
    }
    return s.isEmpty ? nil : s
}

struct ProcRow {
    var pid: Int32
    var cpu: Double     // % of one core; -1 when not measurable
    var mem: Int64      // physical footprint in bytes; -1 when unreadable
    var rss: Int64      // resident size from ps, only for unreadable processes; -1 otherwise
    var gpu: Double     // % of GPU time
    var group: Int
}

struct GroupMeta {
    var id: String
    var kind: String    // claude, task, docker, app, dev, cli, system, monitor
    var label: String
    var detail: String
    var parent: String  // id of the group that started it, or ""
    var root: Int32
}

/// CPU time and resident size for processes this user cannot inspect, read from /bin/ps.
/// Runs off the main queue every couple of seconds; results are handed back on `queue`.
final class ForeignStats {
    private(set) var cpu: [Int32: Double] = [:]
    private(set) var rss: [Int32: Int64] = [:]
    private var prevTime: [Int32: Double] = [:]
    private var prevWall: Double = 0
    private(set) var lastRun: Double = 0
    private var running = false

    func reset() {
        cpu.removeAll(); rss.removeAll(); prevTime.removeAll(); prevWall = 0; lastRun = 0
    }

    func kick(on queue: DispatchQueue) {
        guard !running else { return }
        running = true
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-axo", "pid=,time=,rss="]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var data = Data()
            do {
                try p.run()
                data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
            } catch {
                logLine("ps failed: \(error)")
            }
            let wall = Double(monotonicNs()) / 1e9
            queue.async { self.ingest(data, wall: wall) }
        }
    }

    private static func parseTime(_ s: Substring) -> Double? {
        // [[dd-]hh:]mm:ss.ss
        var days = 0.0
        var rest = s
        if let dash = s.firstIndex(of: "-") {
            days = Double(s[..<dash]) ?? 0
            rest = s[s.index(after: dash)...]
        }
        var total = 0.0
        for part in rest.split(separator: ":") {
            guard let v = Double(part) else { return nil }
            total = total * 60 + v
        }
        return days * 86400 + total
    }

    private func ingest(_ data: Data, wall: Double) {
        running = false
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
        var times: [Int32: Double] = [:]
        var rssNow: [Int32: Int64] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 3, let pid = Int32(f[0]), let t = ForeignStats.parseTime(f[1]) else { continue }
            times[pid] = t
            rssNow[pid] = (Int64(f[2]) ?? 0) * 1024
        }
        if prevWall > 0, wall > prevWall {
            let dt = wall - prevWall
            var out: [Int32: Double] = [:]
            for (pid, t) in times {
                if let before = prevTime[pid], t >= before { out[pid] = (t - before) / dt * 100 }
            }
            cpu = out
        }
        prevTime = times
        prevWall = wall
        rss = rssNow
        lastRun = wall
    }
}

final class ProcTable {
    private(set) var statics: [Int32: ProcStatic] = [:]
    private var prevCPU: [Int32: (start: UInt64, ns: Double)] = [:]
    private var prevNs: UInt64 = 0
    private var prevChildrenNs: Double = 0
    private var userNames: [UInt32: String] = [:]
    private var argBuf = [CChar](repeating: 0, count: max(sysctlInt("kern.argmax") ?? 262144, 262144))
    let myUid = getuid()
    let myPid = getpid()
    let ncpu = Double(sysctlInt("hw.logicalcpu") ?? 1)

    /// Self cost of the last sample (this process + the ps helper), % of one core.
    private(set) var selfCPU: Double = 0

    private struct Live {
        var pid: Int32
        var ppid: Int32
        var uid: UInt32
        var start: UInt64
        var comm: String
    }

    private func listLive() -> [Live] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var buf: [kinfo_proc] = []
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
            let n = size / MemoryLayout<kinfo_proc>.stride + 64
            buf = [kinfo_proc](repeating: kinfo_proc(), count: n)
            size = n * MemoryLayout<kinfo_proc>.stride
            if sysctl(&mib, 3, &buf, &size, nil, 0) == 0 {
                buf.removeLast(n - size / MemoryLayout<kinfo_proc>.stride)
                break
            }
            if errno != ENOMEM { return [] }
        }
        var out: [Live] = []
        out.reserveCapacity(buf.count)
        for var kp in buf {
            let st = kp.kp_proc.p_un.__p_starttime
            let comm = withUnsafePointer(to: &kp.kp_proc.p_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
            }
            out.append(Live(pid: kp.kp_proc.p_pid, ppid: kp.kp_eproc.e_ppid, uid: kp.kp_eproc.e_ucred.cr_uid,
                            start: UInt64(st.tv_sec) &* 1_000_000 &+ UInt64(st.tv_usec), comm: comm))
        }
        return out
    }

    private func userName(_ uid: UInt32) -> String {
        if let n = userNames[uid] { return n }
        var n = String(uid)
        if let pw = getpwuid(uid), let s = pw.pointee.pw_name { n = String(cString: s) }
        userNames[uid] = n
        return n
    }

    func reset() {
        prevCPU.removeAll()
        prevNs = 0
    }

    private func childrenCPUns() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_CHILDREN, &ru)
        let s = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
        return s * 1e9
    }

    /// One pass over all processes. `gpu` is per-pid GPU % (nil when not yet known).
    func sample(nowNs: UInt64, foreign: ForeignStats, gpu: [Int32: Double]?) -> (rows: [ProcRow], groups: [GroupMeta]) {
        let live = listLive()
        let elapsed = prevNs > 0 && nowNs > prevNs ? Double(nowNs - prevNs) : 0
        var nextCPU: [Int32: (start: UInt64, ns: Double)] = [:]
        nextCPU.reserveCapacity(live.count)
        var rows: [ProcRow] = []
        rows.reserveCapacity(live.count)
        var alive: [Int32: Int] = [:]
        alive.reserveCapacity(live.count)
        let wall = wallSeconds()

        for (idx, p) in live.enumerated() {
            alive[p.pid] = idx
            if statics[p.pid]?.start != p.start {
                statics[p.pid] = ProcStatic(pid: p.pid, start: p.start, uid: p.uid, comm: p.comm,
                                            user: userName(p.uid), readArgs: p.uid == myUid, argBuf: &argBuf)
            }
            var row = ProcRow(pid: p.pid, cpu: -1, mem: -1, rss: -1, gpu: gpu?[p.pid] ?? 0, group: 0)
            var ru = rusage_info_v4()
            let ok = p.pid != 0 && withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(p.pid, RUSAGE_INFO_V4, $0)
                }
            } == 0
            if ok {
                let ns = Double(ru.ri_user_time &+ ru.ri_system_time) * ticksToNs
                nextCPU[p.pid] = (p.start, ns)
                if elapsed > 0, let prev = prevCPU[p.pid], prev.start == p.start, ns >= prev.ns {
                    row.cpu = (ns - prev.ns) / elapsed * 100
                } else if elapsed > 0, prevCPU[p.pid] == nil {
                    row.cpu = 0   // started during this interval; counted from next sample
                }
                row.mem = Int64(clamping: ru.ri_phys_footprint)
            } else {
                if let c = foreign.cpu[p.pid] { row.cpu = c }
                if let r = foreign.rss[p.pid] { row.rss = r }
            }
            rows.append(row)
        }

        // Count the ps helper's CPU (finished children) against this monitor, so its own row is honest.
        let childNs = childrenCPUns()
        if elapsed > 0, prevChildrenNs > 0, childNs >= prevChildrenNs,
           let i = alive[myPid], rows[i].cpu >= 0 {
            rows[i].cpu += (childNs - prevChildrenNs) / elapsed * 100
        }
        prevChildrenNs = childNs
        selfCPU = alive[myPid].map { rows[$0].cpu } ?? 0

        // Forget dead processes.
        if statics.count > live.count + 256 {
            statics = statics.filter { alive[$0.key] != nil }
        }
        prevCPU = nextCPU
        prevNs = nowNs

        let groups = assignGroups(live: live, alive: alive, rows: &rows, wall: wall)
        return (rows, groups)
    }

    // MARK: Grouping

    private func cwd(of s: ProcStatic, wall: Double) -> String? {
        guard s.uid == myUid else { return nil }
        if wall - s.cwdReadAt > 15 {
            s.cwd = readCwd(s.pid)
            s.cwdReadAt = wall
        }
        return s.cwd
    }

    /// Paths of macOS's own daemons and agents. /bin and /usr/bin are not on the list: a
    /// user's bash script or ssh session is the user's, not the system's.
    private func isSystemPath(_ p: String) -> Bool {
        p.isEmpty || p.hasPrefix("/System/") || p.hasPrefix("/usr/libexec/") || p.hasPrefix("/usr/sbin/")
            || p.hasPrefix("/sbin/") || p.hasPrefix("/Library/") || p.hasPrefix("/private/")
    }

    /// A command-line program this user runs (not an app bundle, XPC service or system daemon).
    private func isUserCommand(_ s: ProcStatic) -> Bool {
        s.uid == myUid && s.appName == nil && !s.path.contains(".xpc/") && !isSystemPath(s.path)
    }

    private func assignGroups(live: [Live], alive: [Int32: Int], rows: inout [ProcRow], wall: Double) -> [GroupMeta] {
        var children: [Int32: [Int32]] = [:]
        for p in live where p.ppid != p.pid { children[p.ppid, default: []].append(p.pid) }

        var anchorOf: [Int32: Int32] = [:]
        var taskAnchors = Set<Int32>()

        func anchor(_ pid: Int32) -> Int32 {
            if let a = anchorOf[pid] { return a }
            anchorOf[pid] = pid   // guards against cycles
            let a = computeAnchor(pid)
            anchorOf[pid] = a
            return a
        }

        func computeAnchor(_ pid: Int32) -> Int32 {
            guard pid != 0, let i = alive[pid], let s = statics[pid] else { return pid }
            if s.isClaude { return pid }                       // each Claude Code session is a group
            let ppid = live[i].ppid
            guard ppid > 1, alive[ppid] != nil, let ps = statics[ppid] else {
                // Started by launchd: follow the responsible process for XPC services, app helpers
                // and helper VMs. Not for orphaned command-line programs: those would otherwise
                // be credited to whatever terminal app they were first started from.
                if s.resp > 1, s.resp != pid, alive[s.resp] != nil, !isUserCommand(s) { return anchor(s.resp) }
                return pid
            }
            if ps.isClaude && s.isShell {                      // a command a Claude session ran
                taskAnchors.insert(pid)
                return pid
            }
            if ps.isShell || ps.isTerminalHost {
                let pa = anchor(ppid)
                if taskAnchors.contains(pa) { return pa }      // everything a Claude command started
                if s.isShell { return pa }                     // nested shells stay with their terminal
                return pid                                     // a command typed in a terminal
            }
            return anchor(ppid)
        }

        var groups: [GroupMeta] = []
        var groupIndex: [String: Int] = [:]
        var groupOfAnchor: [Int32: Int] = [:]

        func add(_ g: GroupMeta) -> Int {
            if let i = groupIndex[g.id] { return i }
            groupIndex[g.id] = groups.count
            groups.append(g)
            return groups.count - 1
        }

        func project(_ path: String?) -> String { path.map(abbreviateHome) ?? "" }

        /// The command a shell group is "about": its oldest non-shell descendant, so a long-running
        /// server names the group rather than a short-lived `sleep` started next to it.
        func firstCommand(under root: Int32) -> ProcStatic? {
            var queue = children[root] ?? []
            var seen = 0
            var best: ProcStatic?
            while !queue.isEmpty && seen < 200 {
                let p = queue.removeFirst()
                seen += 1
                if let s = statics[p], !s.isShell {
                    if best == nil || s.start < best!.start { best = s }
                    continue
                }
                queue.append(contentsOf: children[p] ?? [])
            }
            return best
        }

        func claudeAncestor(of pid: Int32) -> Int32? {
            var cur = pid
            var hops = 0
            while let i = alive[cur], hops < 64 {
                let pp = live[i].ppid
                if pp <= 1 { return nil }
                if statics[pp]?.isClaude == true { return pp }
                cur = pp
                hops += 1
            }
            return nil
        }

        func groupFor(anchor a: Int32) -> Int {
            if let g = groupOfAnchor[a] { return g }
            let g: Int
            if a == 0 {
                g = add(GroupMeta(id: "kernel", kind: "system", label: "kernel_task", detail: "macOS kernel", parent: "", root: 0))
            } else if let s = statics[a] {
                if a == myPid || (s.isShell == false && s.exe == "whats-my-mac-doing") {
                    g = add(GroupMeta(id: "p\(a)", kind: "monitor", label: "whats-my-mac-doing", detail: "this monitor",
                                      parent: "", root: a))
                } else if s.isClaude {
                    g = add(GroupMeta(id: "p\(a)", kind: "claude", label: "Claude Code",
                                      detail: project(cwd(of: s, wall: wall)), parent: "", root: a))
                } else if taskAnchors.contains(a) {
                    let first = firstCommand(under: a)
                    let label = first?.name ?? "shell command"
                    let dir = first.flatMap { cwd(of: $0, wall: wall) } ?? cwd(of: s, wall: wall)
                    let parent = claudeAncestor(of: a).map { "p\($0)" } ?? ""
                    g = add(GroupMeta(id: "p\(a)", kind: "task", label: label, detail: project(dir), parent: parent, root: a))
                } else if s.path.contains("/Docker.app/") || s.exe.hasPrefix("com.docker") {
                    g = add(GroupMeta(id: "docker", kind: "docker", label: "Docker", detail: "Docker Desktop, its Linux VM and helpers",
                                      parent: "", root: a))
                } else if let app = s.appName {
                    g = add(GroupMeta(id: "app:\(app)", kind: "app", label: app, detail: abbreviateHome(s.path), parent: "", root: a))
                } else if s.exe == "WindowServer" {
                    g = add(GroupMeta(id: "p\(a)", kind: "system", label: "WindowServer", detail: "draws the screen",
                                      parent: "", root: a))
                } else if s.uid != myUid || isSystemPath(s.path) {
                    g = add(GroupMeta(id: "system", kind: "system", label: "macOS services",
                                      detail: "system daemons and agents", parent: "", root: 1))
                } else {
                    let dev = s.isInterp || launchers.contains(s.exe)
                    let parent = claudeAncestor(of: a).map { "p\($0)" } ?? ""
                    g = add(GroupMeta(id: "p\(a)", kind: dev ? "dev" : "cli", label: s.name,
                                      detail: project(cwd(of: s, wall: wall) ?? (s.path.isEmpty ? nil : s.path)),
                                      parent: parent, root: a))
                }
            } else {
                g = add(GroupMeta(id: "system", kind: "system", label: "macOS services",
                                  detail: "system daemons and agents", parent: "", root: 1))
            }
            groupOfAnchor[a] = g
            return g
        }

        for i in rows.indices {
            rows[i].group = groupFor(anchor: anchor(rows[i].pid))
        }
        return groups
    }
}

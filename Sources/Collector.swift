import Foundation
import Darwin

/// Rolling history of the machine-wide numbers, so graphs are full when a page opens.
final class History {
    let capacity: Int
    var t: [Int] = []
    var cpu: [Double] = [], user: [Double] = [], sys: [Double] = []
    var cores: [[Double]]
    var memUsed: [UInt64] = [], memCompressed: [UInt64] = [], swap: [UInt64] = []
    var pressure: [Double] = []
    var gpuUtil: [Double] = [], gpuMem: [UInt64] = []
    var temp: [Double] = []

    init(capacity: Int, cores: Int) {
        self.capacity = capacity
        self.cores = Array(repeating: [], count: cores)
    }

    func append(t ms: Int, cpu c: CPUSample, mem m: MemSample, gpu g: GPUTotals, heat h: HeatSample) {
        func push<T>(_ a: inout [T], _ v: T) {
            a.append(v)
            if a.count > capacity { a.removeFirst(a.count - capacity) }
        }
        push(&t, ms)
        push(&cpu, c.total); push(&user, c.user); push(&sys, c.sys)
        for i in cores.indices { push(&cores[i], i < c.cores.count ? c.cores[i] : 0) }
        push(&memUsed, m.used); push(&memCompressed, m.compressed); push(&swap, m.swapUsed)
        push(&pressure, m.pressure)
        push(&gpuUtil, g.util); push(&gpuMem, g.memUsed)
        push(&temp, h.tempOK ? h.hottest : 0)
    }

    func write(_ j: inout JSON) {
        func nums(_ a: [Double]) -> Void {
            j.raw("[")
            for (i, v) in a.enumerated() { if i > 0 { j.comma() }; j.num1(v) }
            j.raw("]")
        }
        func ints(_ a: [UInt64]) -> Void {
            j.raw("[")
            for (i, v) in a.enumerated() { if i > 0 { j.comma() }; j.int(v) }
            j.raw("]")
        }
        j.raw("{\"t\":[")
        for (i, v) in t.enumerated() { if i > 0 { j.comma() }; j.int(v) }
        j.raw("],\"cpu\":"); nums(cpu)
        j.raw(",\"user\":"); nums(user)
        j.raw(",\"sys\":"); nums(sys)
        j.raw(",\"cores\":[")
        for (i, c) in cores.enumerated() { if i > 0 { j.comma() }; nums(c) }
        j.raw("],\"memUsed\":"); ints(memUsed)
        j.raw(",\"memCompressed\":"); ints(memCompressed)
        j.raw(",\"swap\":"); ints(swap)
        j.raw(",\"pressure\":"); nums(pressure)
        j.raw(",\"gpuUtil\":"); nums(gpuUtil)
        j.raw(",\"gpuMem\":"); ints(gpuMem)
        j.raw(",\"temp\":"); nums(temp)
        j.raw("}")
    }
}

/// Owns all sampling state. Every method runs on `queue`, which is also the queue the
/// server's connections use, so nothing here needs locks.
final class Collector {
    let queue: DispatchQueue
    let historySeconds = 300

    private let cpuSampler = CPUSampler()
    private let memSampler = MemSampler()
    private let gpuSampler = GPUSampler()
    private let heatSampler = HeatSampler()
    private let procTable = ProcTable()
    private let foreign = ForeignStats()
    private let clusters = readCoreClusters()
    private let ncpu = sysctlInt("hw.logicalcpu") ?? 1
    private let history: History

    private var clients: [ObjectIdentifier: Client] = [:]
    private var apiLeaseUntil: Double = 0
    private(set) var live = false
    private var lastFrame: [UInt8] = Array("{}".utf8)
    private var timer: DispatchSourceTimer?
    private var lastCPU = CPUSample()
    private var lastMem = MemSample()
    private var lastGPU = GPUTotals()
    private var lastHeat = HeatSample()
    private var lastRows: [ProcRow] = []
    private var lastGroups: [GroupMeta] = []
    private var psRuns = 0

    init(queue: DispatchQueue) {
        self.queue = queue
        history = History(capacity: historySeconds, cores: ncpu)
    }

    func start() {
        queue.async { [self] in
            _ = self.cpuSampler.sample()     // baseline for the first delta
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    // MARK: Clients

    func addClient(_ c: Client) {
        clients[ObjectIdentifier(c)] = c
        if !live { goLive() }
        var j = JSON(capacity: 256 * 1024)
        j.raw("{\"info\":"); writeInfo(&j)
        j.raw(",\"history\":"); history.write(&j)
        j.raw(",\"meta\":"); writeMeta(&j, onlyUnsent: false)
        j.raw("}")
        c.sendEvent("hello", j.b)
        c.sendEvent("frame", lastFrame)
    }

    func removeClient(_ c: Client) {
        clients.removeValue(forKey: ObjectIdentifier(c))
    }

    var clientCount: Int { clients.count }

    /// The latest frame as JSON. Calling it keeps per-process sampling on for 20 seconds,
    /// so scripts and tests can read process data without holding a page open.
    func snapshot() -> [UInt8] {
        apiLeaseUntil = Double(monotonicNs()) / 1e9 + 20
        if !live { goLive() }
        return buildFrame(fullMeta: true)
    }

    private func goLive() {
        live = true
        procTable.reset()
        foreign.reset()
        gpuSampler.resetPerProcess()
        psRuns = 0
        let now = monotonicNs()
        let gpu = gpuSampler.perProcess(nowNs: now)
        let r = procTable.sample(nowNs: now, foreign: foreign, gpu: gpu)
        lastRows = r.rows
        lastGroups = r.groups
        foreign.kick(on: queue)
        psRuns = 1
    }

    // MARK: Tick

    private func tick() {
        let nowNs = monotonicNs()
        let now = Double(nowNs) / 1e9
        if let c = cpuSampler.sample() { lastCPU = c }
        lastMem = memSampler.sample()
        lastGPU = gpuSampler.totals()
        lastHeat = heatSampler.sample(nowNs: nowNs)
        history.append(t: Int(wallSeconds() * 1000), cpu: lastCPU, mem: lastMem, gpu: lastGPU, heat: lastHeat)

        let wantLive = !clients.isEmpty || now < apiLeaseUntil
        if wantLive && !live { goLive() }
        if !wantLive && live {
            live = false
            lastRows = []
            lastGroups = []
        }
        if live {
            let gpu = gpuSampler.perProcess(nowNs: nowNs)
            let r = procTable.sample(nowNs: nowNs, foreign: foreign, gpu: gpu)
            lastRows = r.rows
            lastGroups = r.groups
            // ps for other users' processes: twice quickly at start, then every 2 seconds.
            if psRuns < 2 || now - foreign.lastRun >= 1.9 {
                foreign.kick(on: queue)
                psRuns += 1
            }
        }
        lastFrame = buildFrame(fullMeta: false)
        for c in clients.values { c.sendEvent("frame", lastFrame) }
    }

    // MARK: JSON

    private func writeInfo(_ j: inout JSON) {
        j.raw("{\"host\":"); j.str(Host.current().localizedName ?? (sysctlString("kern.hostname") ?? "Mac"))
        j.raw(",\"model\":"); j.str(sysctlString("machdep.cpu.brand_string") ?? "")
        j.raw(",\"os\":"); j.str(ProcessInfo.processInfo.operatingSystemVersionString)
        j.raw(",\"ncpu\":"); j.int(ncpu)
        j.raw(",\"clusters\":[")
        for (i, c) in clusters.enumerated() {
            if i > 0 { j.comma() }
            j.raw("{\"name\":"); j.str(c.name)
            j.raw(",\"type\":"); j.str(c.type)
            j.raw(",\"cores\":[")
            for (k, n) in c.cores.enumerated() { if k > 0 { j.comma() }; j.int(n) }
            j.raw("]}")
        }
        j.raw("],\"memTotal\":"); j.int(memSampler.total)
        j.raw(",\"gpuModel\":"); j.str(gpuSampler.model)
        j.raw(",\"gpuCores\":"); j.int(gpuSampler.coreCount)
        j.raw(",\"pid\":"); j.int(Int(getpid()))
        j.raw(",\"uid\":"); j.int(Int(getuid()))
        j.raw(",\"interval\":1,\"historySeconds\":"); j.int(historySeconds)
        j.raw("}")
    }

    private func writeMeta(_ j: inout JSON, onlyUnsent: Bool) {
        j.raw("{")
        var first = true
        for row in lastRows {
            guard let s = procTable.statics[row.pid] else { continue }
            if onlyUnsent {
                if s.metaSent { continue }
                s.metaSent = true
            }
            if !first { j.comma() }
            first = false
            j.raw("\""); j.int(Int(s.pid)); j.raw("\":[")
            j.str(s.name); j.comma()
            j.str(s.exe); j.comma()
            j.str(s.user); j.comma()
            j.str(s.cmd); j.comma()
            j.raw(s.uid == procTable.myUid ? "1" : "0")
            j.raw("]")
        }
        j.raw("}")
    }

    /// fullMeta: include names for every process (for the snapshot API) instead of only the
    /// processes the connected pages have not been told about yet.
    private func buildFrame(fullMeta: Bool) -> [UInt8] {
        var j = JSON(capacity: 64 * 1024)
        let c = lastCPU, m = lastMem, g = lastGPU
        j.raw("{\"t\":"); j.int(Int(wallSeconds() * 1000))
        j.raw(",\"cpu\":{\"total\":"); j.num1(c.total)
        j.raw(",\"user\":"); j.num1(c.user)
        j.raw(",\"sys\":"); j.num1(c.sys)
        j.raw(",\"cores\":[")
        for (i, v) in c.cores.enumerated() { if i > 0 { j.comma() }; j.num1(v) }
        j.raw("]},\"mem\":{\"total\":"); j.int(m.total)
        j.raw(",\"used\":"); j.int(m.used)
        j.raw(",\"app\":"); j.int(m.app)
        j.raw(",\"wired\":"); j.int(m.wired)
        j.raw(",\"compressed\":"); j.int(m.compressed)
        j.raw(",\"cached\":"); j.int(m.cached)
        j.raw(",\"free\":"); j.int(m.free)
        j.raw(",\"swapUsed\":"); j.int(m.swapUsed)
        j.raw(",\"swapTotal\":"); j.int(m.swapTotal)
        j.raw(",\"pressure\":"); j.num1(m.pressure)
        j.raw(",\"level\":"); j.int(m.level)
        j.raw("},\"gpu\":{\"ok\":"); j.raw(g.available ? "true" : "false")
        j.raw(",\"util\":"); j.num1(g.util)
        j.raw(",\"renderer\":"); j.num1(g.renderer)
        j.raw(",\"tiler\":"); j.num1(g.tiler)
        j.raw(",\"memUsed\":"); j.int(g.memUsed)
        j.raw(",\"memAlloc\":"); j.int(g.memAlloc)
        let h = lastHeat
        j.raw("},\"heat\":{\"ok\":"); j.raw(h.tempOK ? "true" : "false")
        j.raw(",\"hottest\":"); j.num1(h.hottest)
        j.raw(",\"average\":"); j.num1(h.average)
        j.raw(",\"sensors\":"); j.int(h.sensors)
        j.raw(",\"gpuWatts\":"); j.num1(h.gpuWatts)
        j.raw(",\"state\":"); j.int(h.state)
        j.raw("},\"live\":"); j.raw(live ? "true" : "false")
        j.raw(",\"clients\":"); j.int(clients.count)
        if live {
            let foreignAge = foreign.lastRun > 0 ? Double(monotonicNs()) / 1e9 - foreign.lastRun : -1
            j.raw(",\"foreignAge\":"); j.num1(foreignAge)
            j.raw(",\"groups\":[")
            for (i, gr) in lastGroups.enumerated() {
                if i > 0 { j.comma() }
                j.raw("["); j.str(gr.id); j.comma(); j.str(gr.kind); j.comma(); j.str(gr.label)
                j.comma(); j.str(gr.detail); j.comma(); j.str(gr.parent); j.comma(); j.int(Int(gr.root)); j.raw("]")
            }
            j.raw("],\"procs\":[")
            for (i, r) in lastRows.enumerated() {
                if i > 0 { j.comma() }
                j.raw("["); j.int(Int(r.pid)); j.comma()
                j.num1(r.cpu); j.comma()
                j.int(Int(r.mem)); j.comma()
                j.num1(r.gpu); j.comma()
                j.int(r.group)
                if r.mem < 0 && r.rss >= 0 { j.comma(); j.int(Int(r.rss)) }
                j.raw("]")
            }
            j.raw("],\"meta\":"); writeMeta(&j, onlyUnsent: !fullMeta)
        }
        j.raw("}")
        return j.b
    }
}

import Foundation
import Darwin
import IOKit

// Machine-wide numbers: CPU ticks per core, memory, swap, pressure, and GPU totals.
// Everything here is cheap (a handful of kernel calls) and runs every second even when
// no page is open, so the graphs have history when one opens.

private let hostPort: mach_port_t = mach_host_self()

struct CPUSample {
    var total: Double = 0      // 0–100, share of all cores
    var user: Double = 0
    var sys: Double = 0
    var cores: [Double] = []   // 0–100 per logical core
}

final class CPUSampler {
    private var prev: [UInt32] = []

    func sample() -> CPUSample? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info = info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let n = Int(cpuCount)
        var cur = [UInt32](repeating: 0, count: n * 4)
        for i in 0..<(n * 4) { cur[i] = UInt32(bitPattern: info[i]) }
        defer { prev = cur }
        guard prev.count == cur.count else { return nil }

        var out = CPUSample()
        out.cores.reserveCapacity(n)
        var sumUser: UInt64 = 0, sumSys: UInt64 = 0, sumAll: UInt64 = 0
        for c in 0..<n {
            let user = UInt64(cur[c * 4 + Int(CPU_STATE_USER)] &- prev[c * 4 + Int(CPU_STATE_USER)])
            let sys = UInt64(cur[c * 4 + Int(CPU_STATE_SYSTEM)] &- prev[c * 4 + Int(CPU_STATE_SYSTEM)])
            let idle = UInt64(cur[c * 4 + Int(CPU_STATE_IDLE)] &- prev[c * 4 + Int(CPU_STATE_IDLE)])
            let nice = UInt64(cur[c * 4 + Int(CPU_STATE_NICE)] &- prev[c * 4 + Int(CPU_STATE_NICE)])
            let all = user + sys + idle + nice
            out.cores.append(all > 0 ? Double(user + sys + nice) / Double(all) * 100 : 0)
            sumUser += user + nice
            sumSys += sys
            sumAll += all
        }
        if sumAll > 0 {
            out.user = Double(sumUser) / Double(sumAll) * 100
            out.sys = Double(sumSys) / Double(sumAll) * 100
            out.total = out.user + out.sys
        }
        return out
    }
}

struct MemSample {
    var total: UInt64 = 0
    var used: UInt64 = 0        // app + wired + compressed (Activity Monitor's "Memory Used")
    var app: UInt64 = 0
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    var cached: UInt64 = 0      // file cache + purgeable; reclaimable
    var free: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var pressure: Double = 0    // 0–100: 100 minus the kernel's "memory free percentage"
    var level: Int = 1          // 1 normal, 2 warning, 4 critical
}

final class MemSampler {
    let total: UInt64 = UInt64(sysctlInt("hw.memsize") ?? 0)
    private let pageSize: UInt64 = UInt64(sysctlInt("hw.pagesize") ?? 16384)

    func sample() -> MemSample {
        var m = MemSample()
        m.total = total
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let purgeable = UInt64(stats.purgeable_count)
            let internalPages = UInt64(stats.internal_page_count)
            m.app = (internalPages > purgeable ? internalPages - purgeable : 0) * pageSize
            m.wired = UInt64(stats.wire_count) * pageSize
            m.compressed = UInt64(stats.compressor_page_count) * pageSize
            m.cached = (UInt64(stats.external_page_count) + purgeable) * pageSize
            m.used = m.app + m.wired + m.compressed
            let accounted = m.used + m.cached
            m.free = total > accounted ? total - accounted : 0
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            m.swapUsed = swap.xsu_used
            m.swapTotal = swap.xsu_total
        }
        if let free = sysctlInt("kern.memorystatus_level") { m.pressure = Double(100 - free) }
        if let level = sysctlInt("kern.memorystatus_vm_pressure_level") { m.level = level }
        return m
    }
}

struct GPUTotals {
    var available = false
    var util: Double = 0
    var renderer: Double = 0
    var tiler: Double = 0
    var memUsed: UInt64 = 0
    var memAlloc: UInt64 = 0
}

/// Reads the same IORegistry entries `ioreg` prints, but through IOKit directly.
final class GPUSampler {
    private var accel: io_service_t = 0
    private var prevUsage: [UInt64: UInt64] = [:]   // registry entry id -> accumulated GPU ns
    private var prevNs: UInt64 = 0
    private(set) var model = ""
    private(set) var coreCount = 0

    private func findAccelerator() {
        if accel != 0 { IOObjectRelease(accel); accel = 0 }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }
        while case let entry = IOIteratorNext(iter), entry != 0 {
            if property(entry, "PerformanceStatistics") as? [String: Any] != nil {
                accel = entry
                model = (property(entry, "model") as? String) ?? ""
                coreCount = (property(entry, "gpu-core-count") as? NSNumber)?.intValue ?? 0
                return
            }
            IOObjectRelease(entry)
        }
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    func totals() -> GPUTotals {
        var g = GPUTotals()
        if accel == 0 { findAccelerator() }
        guard accel != 0 else { return g }
        guard let stats = property(accel, "PerformanceStatistics") as? [String: Any] else {
            findAccelerator()
            return g
        }
        func n(_ k: String) -> Double { (stats[k] as? NSNumber)?.doubleValue ?? 0 }
        g.available = true
        g.util = n("Device Utilization %")
        g.renderer = n("Renderer Utilization %")
        g.tiler = n("Tiler Utilization %")
        g.memUsed = UInt64(n("In use system memory"))
        g.memAlloc = UInt64(n("Alloc system memory"))
        return g
    }

    /// Forget the previous per-process baseline (called when per-process sampling restarts).
    func resetPerProcess() {
        prevUsage.removeAll()
        prevNs = 0
    }

    /// GPU time per pid since the previous call, as a percentage of wall time.
    /// Returns nil on the first call after a reset, when there is nothing to compare against.
    func perProcess(nowNs: UInt64) -> [Int32: Double]? {
        if accel == 0 { findAccelerator() }
        guard accel != 0 else { return nil }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(accel, kIOServicePlane, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        var cur: [UInt64: UInt64] = [:]
        var owner: [UInt64: Int32] = [:]
        while case let child = IOIteratorNext(iter), child != 0 {
            defer { IOObjectRelease(child) }
            guard let creator = property(child, "IOUserClientCreator") as? String,
                  let usage = property(child, "AppUsage") as? [[String: Any]] else { continue }
            // creator looks like "pid 686, WindowServer"
            guard creator.hasPrefix("pid ") else { continue }
            let digits = creator.dropFirst(4).prefix { $0.isNumber }
            guard let pid = Int32(digits) else { continue }
            var total: UInt64 = 0
            for u in usage { total &+= (u["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0 }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(child, &id)
            cur[id] = total
            owner[id] = pid
        }

        defer { prevUsage = cur; prevNs = nowNs }
        guard prevNs != 0, nowNs > prevNs else { return nil }
        let elapsed = Double(nowNs - prevNs)
        var out: [Int32: Double] = [:]
        for (id, total) in cur {
            guard let pid = owner[id] else { continue }
            // A client that appeared since the last sample did all its work in this interval.
            let before = prevUsage[id] ?? 0
            guard total > before else { continue }
            out[pid, default: 0] += Double(total - before) / elapsed * 100
        }
        return out
    }
}

struct CoreCluster {
    var name: String      // e.g. "Super", "Performance", "Efficiency"
    var type: String      // the chip's own letter: P, M or E
    var cores: [Int]      // logical cpu indexes, as reported by host_processor_info
}

/// Which logical CPUs belong to which kind of core. The device tree tags every CPU with a
/// cluster type; sysctl names the performance levels. Matching them by size gives labels.
func readCoreClusters() -> [CoreCluster] {
    let ncpu = sysctlInt("hw.logicalcpu") ?? sysctlInt("hw.ncpu") ?? 1
    var byType: [String: [Int]] = [:]
    let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
    if root != 0 {
        defer { IOObjectRelease(root) }
        var iter: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(root, "IODeviceTree", &iter) == KERN_SUCCESS {
            defer { IOObjectRelease(iter) }
            while case let cpu = IOIteratorNext(iter), cpu != 0 {
                defer { IOObjectRelease(cpu) }
                let id = (IORegistryEntryCreateCFProperty(cpu, "logical-cpu-id" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber)?.intValue
                let typeData = IORegistryEntryCreateCFProperty(cpu, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Data
                guard let id = id, let data = typeData, let first = data.first, first != 0 else { continue }
                byType[String(UnicodeScalar(first)), default: []].append(id)
            }
        }
    }
    let found = byType.values.reduce(0) { $0 + $1.count }
    guard found == ncpu, !byType.isEmpty else {
        return [CoreCluster(name: "Cores", type: "", cores: Array(0..<ncpu))]
    }

    // Fastest kind first: P, then M, then E. sysctl's perflevel0 is also the fastest.
    let rank: [String: Int] = ["P": 0, "M": 1, "E": 2]
    let types = byType.keys.sorted { (rank[$0] ?? 9) < (rank[$1] ?? 9) }
    let levels = sysctlInt("hw.nperflevels") ?? 0
    var clusters: [CoreCluster] = []
    for (i, t) in types.enumerated() {
        let cores = byType[t]!.sorted()
        var name = "\(t) cores"
        if levels == types.count,
           let count = sysctlInt("hw.perflevel\(i).logicalcpu"), count == cores.count,
           let levelName = sysctlString("hw.perflevel\(i).name"), !levelName.isEmpty {
            name = levelName
        }
        clusters.append(CoreCluster(name: name, type: t, cores: cores))
    }
    return clusters
}

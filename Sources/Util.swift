import Foundation
import Darwin

// Small helpers shared by the collector: a fast JSON writer, sysctl access and clocks.

/// Minimal append-only JSON writer. The collector emits one frame a second, so this avoids
/// building Foundation object graphs just to serialise them again.
struct JSON {
    var b: [UInt8] = []

    init(capacity: Int = 4096) { b.reserveCapacity(capacity) }

    mutating func raw(_ s: StaticString) {
        s.withUTF8Buffer { b.append(contentsOf: $0) }
    }

    mutating func rawString(_ s: String) { b.append(contentsOf: s.utf8) }

    mutating func rawBytes(_ bytes: [UInt8]) { b.append(contentsOf: bytes) }

    mutating func str(_ s: String) {
        b.append(34)
        for u in s.utf8 {
            switch u {
            case 34: b.append(92); b.append(34)
            case 92: b.append(92); b.append(92)
            case 10: b.append(92); b.append(110)
            case 13: b.append(92); b.append(114)
            case 9: b.append(92); b.append(116)
            case 0..<32:
                let hex: [UInt8] = Array("0123456789abcdef".utf8)
                b.append(contentsOf: [92, 117, 48, 48, hex[Int(u >> 4)], hex[Int(u & 15)]])
            default: b.append(u)
            }
        }
        b.append(34)
    }

    mutating func int(_ v: Int) {
        if v == 0 { b.append(48); return }
        var n = v.magnitude
        if v < 0 { b.append(45) }
        var tmp: [UInt8] = []
        while n > 0 { tmp.append(UInt8(48 + n % 10)); n /= 10 }
        b.append(contentsOf: tmp.reversed())
    }

    mutating func int(_ v: UInt64) { int(Int(clamping: v)) }

    /// Fixed-point number with one decimal, e.g. 12.3. Non-finite values become 0.
    mutating func num1(_ v: Double) {
        guard v.isFinite else { b.append(48); return }
        let scaled = Int((v * 10).rounded())
        if scaled < 0 { b.append(45) }
        let m = scaled.magnitude
        int(Int(m / 10))
        let frac = m % 10
        if frac != 0 { b.append(46); b.append(UInt8(48 + frac)) }
    }

    mutating func key(_ k: StaticString) {
        b.append(34)
        k.withUTF8Buffer { b.append(contentsOf: $0) }
        b.append(34); b.append(58)
    }

    mutating func comma() { b.append(44) }
}

func sysctlInt(_ name: String) -> Int? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
    if size == 4 {
        var v: Int32 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    if size == 8 {
        var v: Int64 = 0
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    return nil
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

/// Monotonic clock in nanoseconds (keeps counting across sleep-free uptime; fine for deltas).
func monotonicNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

func wallSeconds() -> Double { Date().timeIntervalSince1970 }

func baseName(_ path: String) -> String {
    guard let i = path.lastIndex(of: "/") else { return path }
    return String(path[path.index(after: i)...])
}

func logLine(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

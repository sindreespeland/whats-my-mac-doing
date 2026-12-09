import Foundation
import Darwin
import IOKit

// How warm the chip is, without admin rights:
//   - chip temperatures from the HID temperature sensors (private IOKit calls that monitoring apps
//     have used for years; "PMU tdie*" and "PMU tdev*" are sensors on the chip package)
//   - GPU power from the "GPU Energy" counter in IOReport (private libIOReport)
//   - macOS's own thermal state (public: ProcessInfo.thermalState), which says whether the
//     system has started slowing down to cool off
// Each part degrades on its own: if one is unavailable, the others still report.

struct HeatSample {
    var tempOK = false
    var hottest: Double = 0      // °C, hottest die sensor
    var average: Double = 0      // °C, mean of the die sensors
    var sensors = 0
    var gpuWatts: Double = -1    // -1 when unavailable
    var state = 0                // 0 nominal, 1 fair, 2 serious, 3 critical
}

private typealias HIDCreate = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
private typealias HIDSetMatching = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Int32
private typealias HIDCopyServices = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
private typealias HIDCopyEvent = @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
private typealias HIDCopyProperty = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
private typealias HIDGetFloat = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double

private typealias IORCopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
private typealias IORCreateSubscription = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> OpaquePointer?
private typealias IORCreateSamples = @convention(c) (OpaquePointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias IORCreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias IORGetInt = @convention(c) (CFDictionary, UnsafeMutablePointer<Int32>?) -> Int64
private typealias IORGetString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?

private func sym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as: T.Type) -> T? {
    guard let p = dlsym(handle, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

private let kTemperatureEvent: Int64 = 15
private let kTemperatureField: Int32 = 15 << 16

final class HeatSampler {
    // HID
    private var copyEvent: HIDCopyEvent?
    private var getFloat: HIDGetFloat?
    private var dieSensors: [UnsafeRawPointer] = []
    private var servicesArray: CFArray?          // keeps the service objects alive

    // IOReport
    private var ior: (sub: OpaquePointer, channels: CFMutableDictionary)?
    private var createSamples: IORCreateSamples?
    private var createDelta: IORCreateDelta?
    private var getInt: IORGetInt?
    private var unitLabel: IORGetString?
    private var lastSample: CFDictionary?
    private var lastSampleNs: UInt64 = 0

    init() {
        setUpSensors()
        setUpGPUEnergy()
    }

    private func setUpSensors() {
        let h = dlopen(nil, RTLD_NOW)
        guard let create = sym(h, "IOHIDEventSystemClientCreate", as: HIDCreate.self),
              let setMatching = sym(h, "IOHIDEventSystemClientSetMatching", as: HIDSetMatching.self),
              let copyServices = sym(h, "IOHIDEventSystemClientCopyServices", as: HIDCopyServices.self),
              let copyProperty = sym(h, "IOHIDServiceClientCopyProperty", as: HIDCopyProperty.self),
              let copyEvent = sym(h, "IOHIDServiceClientCopyEvent", as: HIDCopyEvent.self),
              let getFloat = sym(h, "IOHIDEventGetFloatValue", as: HIDGetFloat.self),
              let client = create(kCFAllocatorDefault) else {
            logLine("heat: temperature sensors not available")
            return
        }
        // Apple's vendor usage page for temperature sensors.
        let match = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary
        _ = setMatching(client, match)
        guard let services = copyServices(client)?.takeRetainedValue() else { return }
        servicesArray = services
        for i in 0..<CFArrayGetCount(services) {
            guard let raw = CFArrayGetValueAtIndex(services, i) else { continue }
            let name = copyProperty(raw, "Product" as CFString)?.takeRetainedValue() as? String ?? ""
            if name.hasPrefix("PMU tdie") || name.hasPrefix("PMU tdev") { dieSensors.append(raw) }
        }
        self.copyEvent = copyEvent
        self.getFloat = getFloat
        logLine("heat: \(dieSensors.count) chip temperature sensors")
    }

    private func setUpGPUEnergy() {
        guard let lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW),
              let copyChannels = sym(lib, "IOReportCopyChannelsInGroup", as: IORCopyChannels.self),
              let subscribe = sym(lib, "IOReportCreateSubscription", as: IORCreateSubscription.self),
              let createSamples = sym(lib, "IOReportCreateSamples", as: IORCreateSamples.self),
              let createDelta = sym(lib, "IOReportCreateSamplesDelta", as: IORCreateDelta.self),
              let getInt = sym(lib, "IOReportSimpleGetIntegerValue", as: IORGetInt.self),
              let channelName = sym(lib, "IOReportChannelGetChannelName", as: IORGetString.self),
              let unitLabel = sym(lib, "IOReportChannelGetUnitLabel", as: IORGetString.self),
              let all = copyChannels("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else {
            logLine("heat: GPU energy counter not available")
            return
        }
        // Subscribe to the one channel we need rather than all few hundred.
        guard let mutable = (all as NSDictionary).mutableCopy() as? NSMutableDictionary,
              let list = mutable["IOReportChannels"] as? [NSDictionary] else { return }
        let gpu = list.filter { (channelName($0 as CFDictionary)?.takeUnretainedValue() as String?) == "GPU Energy" }
        guard !gpu.isEmpty else { logLine("heat: no GPU Energy channel"); return }
        mutable["IOReportChannels"] = gpu as NSArray
        var subbed: Unmanaged<CFMutableDictionary>?
        guard let sub = subscribe(nil, mutable as CFMutableDictionary, &subbed, 0, nil),
              let channels = subbed?.takeRetainedValue() else {
            logLine("heat: IOReport subscription refused")
            return
        }
        ior = (sub, channels)
        self.createSamples = createSamples
        self.createDelta = createDelta
        self.getInt = getInt
        self.unitLabel = unitLabel
    }

    private func readTemperatures(_ s: inout HeatSample) {
        guard let copyEvent = copyEvent, let getFloat = getFloat else { return }
        var sum = 0.0, n = 0, hottest = -Double.infinity
        for sensor in dieSensors {
            guard let ev = copyEvent(sensor, kTemperatureEvent, 0, 0) else { continue }
            let t = getFloat(ev, kTemperatureField)
            Unmanaged<CFTypeRef>.fromOpaque(ev).release()
            guard t > 0, t < 150 else { continue }     // unused sensors report nonsense
            sum += t; n += 1
            hottest = max(hottest, t)
        }
        if n > 0 {
            s.tempOK = true
            s.hottest = hottest
            s.average = sum / Double(n)
            s.sensors = n
        }
    }

    private func readGPUWatts(_ s: inout HeatSample, nowNs: UInt64) {
        guard let ior = ior, let createSamples = createSamples, let createDelta = createDelta,
              let getInt = getInt, let unitLabel = unitLabel,
              let sample = createSamples(ior.sub, ior.channels, nil)?.takeRetainedValue() else { return }
        defer { lastSample = sample; lastSampleNs = nowNs }
        guard let prev = lastSample, nowNs > lastSampleNs,
              let delta = createDelta(prev, sample, nil)?.takeRetainedValue(),
              let items = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return }
        var joules = 0.0
        for item in items {
            let value = Double(getInt(item as CFDictionary, nil))
            let unit = (unitLabel(item as CFDictionary)?.takeUnretainedValue() as String?) ?? "nJ"
            let scale: Double = unit.hasPrefix("mJ") ? 1e-3 : unit.hasPrefix("uJ") || unit.hasPrefix("µJ") ? 1e-6 : 1e-9
            joules += value * scale
        }
        s.gpuWatts = joules / (Double(nowNs - lastSampleNs) / 1e9)
    }

    func sample(nowNs: UInt64) -> HeatSample {
        var s = HeatSample()
        readTemperatures(&s)
        readGPUWatts(&s, nowNs: nowNs)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: s.state = 0
        case .fair: s.state = 1
        case .serious: s.state = 2
        case .critical: s.state = 3
        @unknown default: s.state = 0
        }
        return s
    }
}

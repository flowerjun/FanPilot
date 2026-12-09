import Foundation

/// Live power per part, in watts, the way `powermetrics` reports it.
public struct PowerBreakdown: Codable, Equatable {
    public init() {}
    public var cpu: Double?
    public var gpu: Double?
    /// Neural Engine.
    public var ane: Double?
    public var dram: Double?
    /// CPU power per core cluster, keyed by perflevel (0 = the fastest cores).
    public var clusters: [Int: Double] = [:]
}

/// Apple Silicon energy counters from IOReport's "Energy Model" group. The counters are
/// cumulative, so watts = Δenergy / Δtime between two samples. (IOReportCreateSamplesDelta
/// returns 0 for the CPU channels on M5, so the difference is taken here.)
///
/// On M5 the CPU, ANE and DRAM counters stay frozen, even for root, except while `powermetrics`
/// samples (GPU always advances). The fan service therefore asks powermetrics itself; this
/// meter covers M1–M4 and the GPU.
///
/// IOReport is private; it's loaded with dlopen so a Mac without it (or without the group,
/// e.g. Intel) simply reports nil instead of failing to launch.
public final class PowerMeter {
    private typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias CreateSubscription = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
    private typealias CreateSamples = @convention(c) (AnyObject, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias IntegerValue = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias StringOf = @convention(c) (CFDictionary) -> Unmanaged<CFString>?

    private var createSamples: CreateSamples?
    private var integerValue: IntegerValue?
    private var channelName: StringOf?
    private var unitLabel: StringOf?
    private var subscription: AnyObject?
    private var channels: CFMutableDictionary?
    private var last: (time: Date, energy: [String: Double])?

    public var available: Bool { subscription != nil }

    public init() {
        guard let lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        func sym<T>(_ name: String, _: T.Type) -> T? { dlsym(lib, name).map { unsafeBitCast($0, to: T.self) } }
        guard let copy = sym("IOReportCopyChannelsInGroup", CopyChannels.self),
              let subscribe = sym("IOReportCreateSubscription", CreateSubscription.self),
              let samples = sym("IOReportCreateSamples", CreateSamples.self),
              let value = sym("IOReportSimpleGetIntegerValue", IntegerValue.self),
              let name = sym("IOReportChannelGetChannelName", StringOf.self),
              let unit = sym("IOReportChannelGetUnitLabel", StringOf.self),
              let group = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, CFDictionaryGetCount(group), group)
        else { return }
        var subbed: Unmanaged<CFMutableDictionary>?
        guard let sub = subscribe(nil, mutable, &subbed, 0, nil)?.takeRetainedValue() else { return }
        subbed?.release()
        createSamples = samples; integerValue = value; channelName = name; unitLabel = unit
        subscription = sub; channels = mutable
    }

    /// Cumulative energy per channel, in joules.
    private func energy() -> [String: Double]? {
        guard let sub = subscription, let channels, let createSamples, let integerValue, let channelName, let unitLabel,
              let sample = createSamples(sub, channels, nil)?.takeRetainedValue() as NSDictionary?,
              let items = sample["IOReportChannels"] as? [NSDictionary] else { return nil }
        var out: [String: Double] = [:]
        for item in items {
            let c = item as CFDictionary
            guard let name = channelName(c)?.takeUnretainedValue() as String? else { continue }
            // Per-core detail and SRAM rails only repeat what the cluster totals already hold.
            if name.contains("DTL") || name.contains("SRAM") { continue }
            let scale: Double
            switch unitLabel(c)?.takeUnretainedValue() as String? {
            case "mJ": scale = 1e-3
            case "uJ", "µJ": scale = 1e-6
            case "nJ": scale = 1e-9
            default: continue
            }
            out[name, default: 0] += Double(integerValue(c, 0)) * scale
        }
        return out
    }

    /// Watts since the previous call; nil on the first call and where IOReport isn't available.
    public func read() -> PowerBreakdown? {
        guard let now = energy() else { return nil }
        let time = Date()
        defer { last = (time, now) }
        guard let last, case let dt = time.timeIntervalSince(last.time), dt > 0.2 else { return nil }
        func watts(_ name: String) -> Double? {
            guard let a = last.energy[name], let b = now[name], b >= a else { return nil }
            // As root, the first interval after subscribing jumped to 1,610 W once on an M5 Pro
            // (the counter catching up). No Mac chip part draws anywhere near 500 W.
            let w = (b - a) / dt
            return w < 500 ? w : nil
        }
        func sum(_ match: (String) -> Bool) -> Double? {
            let parts = now.keys.filter(match).compactMap(watts)
            return parts.isEmpty ? nil : parts.reduce(0, +)
        }
        var p = PowerBreakdown()
        p.cpu = watts("CPU Energy")
        p.gpu = watts("GPU Energy") ?? watts("GPU")
        p.ane = sum { $0.hasPrefix("ANE") }
        p.dram = sum { $0.hasPrefix("DRAM") }
        // Cluster totals: "PCPU", "MCPU0", "ECPU", "PACC0_CPU", "EACC_CPU" … — not the per-core
        // "MCPU0_3" / "PACC_2" entries. P* clusters are perflevel 0, the rest perflevel 1.
        for name in now.keys where name.contains("CPU") && !name.contains("Energy") && name.range(of: #"_\d+$"#, options: .regularExpression) == nil {
            guard let w = watts(name) else { continue }
            p.clusters[name.hasPrefix("P") ? 0 : 1, default: 0] += w
        }
        return p
    }
}


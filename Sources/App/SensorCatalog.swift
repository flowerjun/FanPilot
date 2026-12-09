import Combine
import Foundation
import IOKit

/// Every sensor this Mac exposes, grouped the way TG Pro / iStat Menus / Stats list them:
/// temperatures by part, plus the power, voltage and current rails.
///
/// Two sources, both readable without root:
/// - SMC keys (T* °C, P* W, V* V, I* A). Apple doesn't document them; a key gets a plain name
///   only where its meaning was checked on a real Mac (a value cross-check or a load test).
///   Everything else is still listed, under its raw key, as TG Pro does.
/// - Apple Silicon HID sensors, which carry real names. Only the ones the SMC doesn't already
///   cover are taken: the SSD (NAND) and the battery gas gauge.

enum SensorKind: String, CaseIterable {
    case temperature, power, voltage, current

    var title: String {
        switch self {
        case .temperature: return tr("온도", "Temperature")
        case .power: return tr("전력", "Power")
        case .voltage: return tr("전압", "Voltage")
        case .current: return tr("전류", "Current")
        }
    }

    var unit: String {
        switch self {
        case .temperature: return "°C"
        case .power: return "W"
        case .voltage: return "V"
        case .current: return "A"
        }
    }

    /// Values outside this range are unpopulated or garbage (0, -3e8, 1.6e7 …) and are hidden.
    func plausible(_ v: Double) -> Bool {
        switch self {
        case .temperature: return v > 5 && v < 150
        case .power: return v > 0 && v < 1000
        case .voltage: return v > 0.05 && v < 30
        case .current: return v > 0 && v < 50
        }
    }
}

enum SensorGroup: String, CaseIterable {
    case cpu, gpu, soc, memory, storage, battery, psu, pmu, wireless, chassis
    case input, system
    case other

    var title: String {
        switch self {
        case .cpu: return tr("CPU 코어", "CPU cores")
        case .gpu: return tr("GPU", "GPU")
        case .soc: return tr("칩 (SoC)", "Chip (SoC)")
        case .memory: return tr("메모리", "Memory")
        case .storage: return tr("SSD (내장 저장장치)", "SSD (internal)")
        case .battery: return tr("배터리", "Battery")
        case .psu: return tr("전원 공급 장치 (PSU)", "Power supply (PSU)")
        case .pmu: return tr("전원 관리 칩 (PMU)", "Power management (PMU)")
        case .wireless: return tr("Wi-Fi · 블루투스", "Wi-Fi · Bluetooth")
        case .chassis: return tr("본체 · 공기 흐름", "Enclosure · airflow")
        case .input: return tr("전원 입력", "Power input")
        case .system: return tr("Mac 전체", "Whole Mac")
        case .other: return tr("기타 (원시 키)", "Other (raw keys)")
        }
    }
}

struct SensorReading: Identifiable, Equatable {
    /// SMC key ("Tp0C") or "hid:<product>".
    let id: String
    let kind: SensorKind
    let group: SensorGroup
    /// Plain name where known; nil shows the raw key.
    let name: String?
    let value: Double

    var key: String { id.hasPrefix("hid:") ? "HID" : id }
    var label: String { name ?? id }
}

/// Which group (and, where verified, which name) an SMC key belongs to.
enum SensorCatalog {
    /// Keys whose meaning was checked: P = V × I on the same rail, or a matching HID sensor.
    static let named: [String: (SensorGroup, () -> String)] = [
        "PSTR": (.system, { tr("Mac 전체 소비 전력", "Whole-Mac draw") }),
        "PDTR": (.input, { tr("전원 어댑터 입력", "Adapter input") }),
        "VD0R": (.input, { tr("전원 어댑터 입력", "Adapter input") }),
        "ID0R": (.input, { tr("전원 어댑터 입력", "Adapter input") }),
        "PPBR": (.battery, { tr("배터리 레일 전력", "Battery rail power") }),
        "IPBR": (.battery, { tr("배터리 충방전", "Battery charge/discharge") }),
        "VP0R": (.battery, { tr("배터리 전압", "Battery voltage") }),
        "TB0T": (.battery, { tr("배터리 1", "Battery 1") }),
        "TB1T": (.battery, { tr("배터리 2", "Battery 2") }),
        "TB2T": (.battery, { tr("배터리 3", "Battery 3") }),
        "TW0P": (.wireless, { tr("무선 모듈", "Wireless module") }),
        "TH0x": (.storage, { tr("SSD 최고", "SSD max") }),
        "TH0a": (.storage, { tr("SSD A", "SSD A") }),
        "TH0b": (.storage, { tr("SSD B", "SSD B") }),
        "Ts0P": (.chassis, { tr("팜레스트 1", "Palm rest 1") }),
        "Ts1P": (.chassis, { tr("팜레스트 2", "Palm rest 2") }),
        "TCHP": (.chassis, { tr("충전 회로", "Charger") }),
        "TPDX": (.pmu, { tr("PMU 1 최고", "PMU 1 max") }),
        "TRDX": (.pmu, { tr("PMU 2 최고", "PMU 2 max") }),
        "TUDX": (.pmu, { tr("PMU 3 최고", "PMU 3 max") }),
    ]

    /// Intel Macs (MacBook, iMac, Mac mini, Mac Pro): the long-documented key names. Only used
    /// when the Mac has no Apple Silicon layout, because some letters mean something else there
    /// (Tp* is the CPU on Apple Silicon but the power supply on Intel).
    static let namedIntel: [String: (SensorGroup, () -> String)] = [
        "TC0P": (.cpu, { tr("CPU 근접", "CPU proximity") }),
        "TC0D": (.cpu, { tr("CPU 다이", "CPU die") }),
        "TC0E": (.cpu, { tr("CPU 다이 (가상)", "CPU die (virtual)") }),
        "TC0F": (.cpu, { tr("CPU 다이 (필터)", "CPU die (filtered)") }),
        "TCXC": (.cpu, { tr("CPU PECI", "CPU PECI") }),
        "TG0P": (.gpu, { tr("GPU 근접", "GPU proximity") }),
        "TG0D": (.gpu, { tr("GPU 다이", "GPU die") }),
        "TM0P": (.memory, { tr("메모리 근접", "Memory proximity") }),
        "TA0P": (.chassis, { tr("주변 공기", "Ambient air") }),
        "TPCD": (.soc, { tr("칩셋 (PCH) 다이", "Chipset (PCH) die") }),
        "Tp0P": (.psu, { tr("전원 공급 장치 근접", "Power supply proximity") }),
        "TL0P": (.chassis, { tr("디스플레이", "Display") }),
        "TH0P": (.storage, { tr("SSD 근접", "SSD proximity") }),
    ]

    static func classify(_ key: String, cpuPrefixes: [String]) -> (group: SensorGroup, name: String?) {
        let intel = cpuPrefixes.isEmpty
        if let n = named[key] ?? (intel ? namedIntel[key] : nil) { return (n.0, n.1()) }
        func has(_ prefixes: String...) -> Bool { prefixes.contains { key.hasPrefix($0) } }
        switch key.first {
        case "T":
            if cpuPrefixes.contains(where: { key.hasPrefix($0) }) || (intel && has("TC")) { return (.cpu, nil) }
            if intel && has("Tp") { return (.psu, nil) }
            if has("Tg", "TG") { return (.gpu, nil) }
            if has("TPD", "TRD", "TUD") { return (.pmu, nil) }          // match the HID "PMU tdie" values
            if has("TB") { return (.battery, nil) }
            if has("TH") { return (.storage, nil) }
            if has("Ta") { return (.chassis, nil) }                     // airflow / ambient
            if intel && has("TM", "Tm") { return (.memory, nil) }      // Intel memory
            if !intel && has("Ts", "TV", "Tf", "TC") { return (.soc, nil) }   // rise with load on the die
            if intel && has("TP") { return (.soc, nil) }                // Intel platform controller hub
            if intel && has("TL") { return (.chassis, nil) }            // display
            return (.other, nil)
        default:
            return (.other, nil)
        }
    }
}

/// Reads every sensor on demand. Built only when the user opens the sensor list (enumerating
/// the SMC is the expensive part) and polled only while that list is on screen.
final class SensorScanner {
    private let smc: SMC?
    private let keys: [(key: String, kind: SensorKind, group: SensorGroup, name: String?)]
    private let hid = HIDSensors()

    init() {
        smc = try? SMC()
        guard let smc else { keys = []; return }
        let all = smc.allKeys()
        let temps = all.filter { $0.hasPrefix("T") }
        let cpu = Sensors.cpuPrefixes(temps)
        var out: [(String, SensorKind, SensorGroup, String?)] = []
        for key in all {
            let kind: SensorKind
            switch key.first {
            case "T": kind = .temperature
            case "P": kind = .power
            case "V": kind = .voltage
            case "I": kind = .current
            default: continue
            }
            // Only numeric formats; flags and strings share these prefixes.
            guard let type = try? smc.typeName(key), ["flt ", "sp78", "fpe2", "ui16", "ui32"].contains(type) else { continue }
            // P/V/I keys come in long families; ints there are counters, not readings.
            if kind != .temperature && type != "flt " { continue }
            let c = kind == .temperature ? SensorCatalog.classify(key, cpuPrefixes: cpu)
                : (SensorCatalog.named[key].map { ($0.0, $0.1()) } ?? (group: SensorGroup.other, name: nil))
            out.append((key, kind, c.group, c.name))
        }
        keys = out
    }

    /// `groups`: only these sensor groups (nil = all).
    func read(groups: Set<SensorGroup>? = nil) -> [SensorReading] {
        var out: [SensorReading] = []
        if let smc {
            for k in keys where groups?.contains(k.group) ?? true {
                guard let v = try? smc.read(k.key).double, v.isFinite, k.kind.plausible(v) else { continue }
                out.append(SensorReading(id: k.key, kind: k.kind, group: k.group, name: k.name, value: v))
            }
        }
        if groups.map({ $0.contains(.storage) || $0.contains(.battery) }) ?? true {
            out += hid.read().filter { groups?.contains($0.group) ?? true }
        }
        return out
    }
}

// MARK: - Apple Silicon HID sensors

// Private IOKit API (what Stats and other monitors use); absent symbols would fail at link time,
// and on Intel the matching simply returns no services.
@_silgen_name("IOHIDEventSystemClientCreate")
private func IOHIDEventSystemClientCreate(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func IOHIDEventSystemClientSetMatching(_ client: AnyObject, _ matching: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func IOHIDEventSystemClientCopyServices(_ client: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty")
private func IOHIDServiceClientCopyProperty(_ service: AnyObject, _ key: CFString) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func IOHIDServiceClientCopyEvent(_ service: AnyObject, _ type: Int64, _ options: Int32, _ timestamp: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue")
private func IOHIDEventGetFloatValue(_ event: AnyObject, _ field: Int32) -> Double

private final class HIDSensors {
    private static let temperatureEvent: Int64 = 15
    private var services: [(service: AnyObject, id: String, group: SensorGroup, name: String)] = []
    private var client: AnyObject?

    init() {
        guard let c = IOHIDEventSystemClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        client = c
        _ = IOHIDEventSystemClientSetMatching(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let list = (IOHIDEventSystemClientCopyServices(c)?.takeRetainedValue() as? [AnyObject]) ?? []
        var seen = Set<String>()
        for s in list {
            guard let product = IOHIDServiceClientCopyProperty(s, "Product" as CFString)?.takeRetainedValue() as? String,
                  !seen.contains(product) else { continue }
            let entry: (SensorGroup, String)
            if product.hasPrefix("NAND") {
                // "NAND CH0 temp" → "SSD NAND CH0"
                entry = (.storage, "SSD " + product.replacingOccurrences(of: " temp", with: ""))
            } else if product == "gas gauge battery" {
                entry = (.battery, tr("배터리 (잔량 측정 칩)", "Battery (gas gauge)"))
            } else {
                continue   // PMU die sensors duplicate the SMC TPD*/TRD*/TUD* keys
            }
            seen.insert(product)
            services.append((s, "hid:" + product, entry.0, entry.1))
        }
    }

    func read() -> [SensorReading] {
        services.compactMap { s in
            guard let e = IOHIDServiceClientCopyEvent(s.service, Self.temperatureEvent, 0, 0)?.takeRetainedValue() else { return nil }
            let v = IOHIDEventGetFloatValue(e, Int32(Self.temperatureEvent << 16))
            guard v.isFinite, SensorKind.temperature.plausible(v) else { return nil }
            return SensorReading(id: s.id, kind: .temperature, group: s.group, name: s.name, value: v)
        }
    }
}

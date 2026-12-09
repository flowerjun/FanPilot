import Foundation
import IOKit

/// Startup-disk throughput from the block storage driver's cumulative byte counters.
final class DiskIOMeter {
    private var last: (time: Date, read: UInt64, write: UInt64)?

    private func totals() -> (UInt64, UInt64)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var read: UInt64 = 0, write: UInt64 = 0, found = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let stats = IORegistryEntryCreateCFProperty(entry, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            found = true
        }
        return found ? (read, write) : nil
    }

    /// Bytes per second read / written since the previous call (all internal and external disks).
    func read() -> (read: Double, write: Double)? {
        guard let (r, w) = totals() else { return nil }
        let time = Date()
        defer { last = (time, r, w) }
        guard let last, case let dt = time.timeIntervalSince(last.time), dt > 0.2, r >= last.read, w >= last.write else { return nil }
        return (Double(r - last.read) / dt, Double(w - last.write) / dt)
    }
}

/// Battery flow from the battery's own gauge, the figure macOS itself uses. SMC `PPBR` has no
/// sign and stays around 0.5 W even while macOS reports 0 mA (on adapter, charge held at 80 %),
/// so it can't tell charging, discharging and "not in use" apart.
struct BatteryFlow: Equatable {
    /// Positive while charging, negative while the battery is supplying the Mac.
    let watts: Double
    let onAdapter: Bool

    static func read() -> BatteryFlow? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any],
              // Desktops (Mac mini, Mac Studio) publish an AppleSmartBattery entry too, so the
              // service alone doesn't mean there is a battery.
              (d["BatteryInstalled"] as? Bool) == true,
              let mv = (d["Voltage"] as? NSNumber)?.doubleValue,
              let raw = (d["InstantAmperage"] as? NSNumber) ?? (d["Amperage"] as? NSNumber) else { return nil }
        // Older macOS reports a negative current as its unsigned 64-bit twin.
        let ma = Double(Int64(bitPattern: raw.uint64Value))
        return BatteryFlow(watts: ma * mv / 1_000_000, onAdapter: (d["ExternalConnected"] as? Bool) ?? false)
    }
}

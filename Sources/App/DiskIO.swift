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

import Combine
import Foundation

/// Monitor sub-tabs. Overview is the original Monitor page; the rest drill into one part.
enum MonitorSection: String, CaseIterable {
    case overview, cpu, gpu, memory, storage, power, sensors

    var title: String {
        switch self {
        case .overview: return tr("개요", "Home")
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return tr("메모리", "RAM")
        case .storage: return tr("저장장치", "Disk")
        case .power: return tr("전력", "Power")
        case .sensors: return tr("센서", "Sensors")
        }
    }

    /// Sensor groups this page shows; nil = every sensor. Reading all ~400 SMC keys takes
    /// ~60 ms, so a page reads only what it draws (the CPU page: ~60 keys, Power: none).
    var sensorGroups: Set<SensorGroup>? {
        switch self {
        case .overview, .power, .memory: return []
        case .cpu: return [.cpu]
        case .gpu: return [.gpu]
        case .storage: return [.storage]
        case .sensors: return nil
        }
    }

    /// Pages that show chip watts (and so keep powermetrics running in the fan service).
    var showsPower: Bool { self == .cpu || self == .gpu || self == .power }
}

/// One CPU core cluster, from sysctl: perflevel 0 is the fastest kind of core.
struct CoreCluster: Identifiable {
    let level: Int
    let name: String        // "Super", "Performance", "Efficiency" as macOS reports it
    let cores: Int
    var id: Int { level }

    var title: String {
        switch name {
        case "Super": return tr("슈퍼 코어", "Super cores")
        case "Performance": return tr("성능 코어", "Performance cores")
        case "Efficiency": return tr("효율 코어", "Efficiency cores")
        default: return name.isEmpty ? tr("코어", "Cores") : name
        }
    }

    static let all: [CoreCluster] = {
        func int(_ key: String) -> Int {
            var v: Int32 = 0; var size = MemoryLayout<Int32>.size
            return sysctlbyname(key, &v, &size, nil, 0) == 0 ? Int(v) : 0
        }
        func string(_ key: String) -> String {
            var size = 0
            guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "" }
            var buf = [CChar](repeating: 0, count: size)
            return sysctlbyname(key, &buf, &size, nil, 0) == 0 ? String(cString: buf) : ""
        }
        let levels = max(1, int("hw.nperflevels"))
        let out = (0..<levels).map { CoreCluster(level: $0, name: string("hw.perflevel\($0).name"), cores: int("hw.perflevel\($0).physicalcpu")) }
            .filter { $0.cores > 0 }
        return out.isEmpty ? [CoreCluster(level: 0, name: "", cores: int("hw.physicalcpu"))] : out
    }()

    /// Which cluster an Apple Silicon CPU temperature key belongs to: Tp* is perflevel 0;
    /// Te* (M1–M4) and Tm* (M5) are perflevel 1. Intel has a single cluster.
    static func level(ofTemperatureKey key: String) -> Int {
        guard Sensors.isAppleSilicon else { return 0 }
        return key.hasPrefix("Tp") ? 0 : 1
    }

    /// CPU numbers belonging to each cluster. macOS numbers the slower cluster first
    /// (perflevel 1, then 0), the same order host_processor_info reports per-core load in.
    static func coreIndices(level: Int) -> Range<Int> {
        let ordered = all.sorted { $0.level > $1.level }
        var start = 0
        for c in ordered {
            if c.level == level { return start..<(start + c.cores) }
            start += c.cores
        }
        return 0..<0
    }
}

/// Power per part, each value with where it came from.
struct PowerReadings: Equatable {
    struct Value: Equatable { let watts: Double; let source: String }
    var system: Value?      // whole Mac
    var adapter: Value?     // drawn from the power adapter
    var battery: Value?     // into / out of the battery (absolute)
    var batteryFlow: BatteryFlow?
    var package: Value?     // the chip package (CPU + GPU + rest of the SoC)
    var cpu: Value?
    var gpu: Value?
    var ane: Value?
    var dram: Value?
    var clusters: [Int: Double] = [:]
}

struct ProcessUsage: Identifiable, Equatable {
    let pid: Int32
    let name: String
    /// Percent of one core, like Activity Monitor (a process using 3 cores fully shows 300%).
    let cpu: Double
    var id: Int32 { pid }
}

/// Memory page: one host_statistics64 call plus two sysctls.
struct MemoryDetail: Equatable {
    var usage: MemoryUsage
    var swapUsed: Double      // bytes
    var swapTotal: Double
    /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical.
    var pressure: Int

    static func current() -> MemoryDetail? {
        guard let u = MemoryUsage.current() else { return nil }
        var sw = xsw_usage(); var size = MemoryLayout<xsw_usage>.size
        let swapOK = sysctlbyname("vm.swapusage", &sw, &size, nil, 0) == 0
        var level: Int32 = 0; size = MemoryLayout<Int32>.size
        let p = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? Int(level) : 0
        return MemoryDetail(usage: u, swapUsed: swapOK ? Double(sw.xsu_used) : 0, swapTotal: swapOK ? Double(sw.xsu_total) : 0, pressure: p)
    }
}

struct ProcessMemory: Identifiable, Equatable {
    let pid: Int32
    let name: String
    let bytes: Double
    /// true: the "Memory" figure Activity Monitor shows (physical footprint). false: another
    /// user's process (root, system), which only reports resident memory to an app.
    let footprint: Bool
    var id: Int32 { pid }
}

struct DeepSample {
    let time: Date
    let cpuW, gpuW, systemW, packageW: Double?
    let readBps, writeBps: Double?
    let ssdTemp: Double?
    var memUsed: Double? = nil, memCompressed: Double? = nil, swapUsed: Double? = nil   // bytes
}

/// Everything the detail sub-tabs show. Sampling runs on a background queue every 2 s, and
/// only while a detail sub-tab is on screen; the overview and menu bar never pay for it.
@MainActor
final class DeepMonitor: ObservableObject {
    @Published var section: MonitorSection = UserDefaults.standard.string(forKey: "monitorSection").flatMap(MonitorSection.init) ?? .overview {
        didSet {
            UserDefaults.standard.set(section.rawValue, forKey: "monitorSection")
            ticks = 0
            updateRunning()
            if timer != nil { tick() }   // fill the new page now, not on the next 2 s tick
        }
    }
    @Published private(set) var sensors: [SensorReading] = []
    @Published private(set) var power = PowerReadings()
    @Published private(set) var diskIO: (read: Double, write: Double)?
    @Published private(set) var processes: [ProcessUsage] = []
    @Published private(set) var memory: MemoryDetail?
    @Published private(set) var memoryProcesses: [ProcessMemory] = []
    @Published private(set) var history: [DeepSample] = []
    /// Sensor list UI state.
    @Published var sensorKind = SensorKind.temperature
    @Published var expanded: Set<SensorGroup> = []
    static let historyLimit = 150   // 5 minutes

    private var visible = false
    private var timer: Timer?
    private let queue = DispatchQueue(label: "com.flowerjun.fanpilot.deepmonitor", qos: .utility)
    nonisolated(unsafe) private var engine: Engine?   // created and used only on `queue`
    private var busy = false
    private var ticks = 0

    func appeared() { visible = true; updateRunning() }
    func disappeared() { visible = false; updateRunning() }

    private func updateRunning() {
        let run = visible && section != .overview
        if run, timer == nil {
            tick()
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !run {
            timer?.invalidate(); timer = nil
        }
    }

    private func tick() {
        guard !busy else { return }   // a slow sample (first SMC scan) never queues up
        busy = true
        let page = section
        // `ps` costs ~2.6 % CPU at a 2 s cadence; its %CPU is a decaying average anyway,
        // so every third tick (6 s) shows the same picture for a third of the cost.
        let wantProcesses = (page == .cpu || page == .memory) && ticks % 3 == 0
        ticks += 1
        queue.async { [weak self] in
            guard let self else { return }
            if self.engine == nil { self.engine = Engine() }
            guard let s = self.engine?.sample(groups: page.sensorGroups, power: page.showsPower,
                                              disk: page == .storage, memory: page == .memory,
                                              processes: wantProcesses ? (page == .memory ? .memory : .cpu) : nil) else { return }
            DispatchQueue.main.async {
                self.busy = false
                self.apply(s)
            }
        }
    }

    private func apply(_ s: Engine.Sample) {
        if s.sensors != sensors { sensors = s.sensors }
        if s.power != power { power = s.power }
        diskIO = s.disk
        if let p = s.processes, p != processes { processes = p }
        if let p = s.memoryProcesses, p != memoryProcesses { memoryProcesses = p }
        if s.memory != memory { memory = s.memory }
        let ssd = s.sensors.filter { $0.group == .storage && $0.kind == .temperature }.map(\.value).max()
        if history.count >= Self.historyLimit { history.removeFirst() }
        history.append(DeepSample(time: Date(), cpuW: s.power.cpu?.watts, gpuW: s.power.gpu?.watts, systemW: s.power.system?.watts,
                                  packageW: s.power.package?.watts, readBps: s.disk?.read, writeBps: s.disk?.write, ssdTemp: ssd,
                                  memUsed: s.memory?.usage.used, memCompressed: s.memory?.usage.compressed, swapUsed: s.memory?.swapUsed))
    }

    /// Background half: owns the SMC, IOReport and disk counters.
    private final class Engine {
        struct Sample {
            let sensors: [SensorReading]
            let power: PowerReadings
            let disk: (read: Double, write: Double)?
            let processes: [ProcessUsage]?
            var memory: MemoryDetail? = nil
            var memoryProcesses: [ProcessMemory]? = nil
        }

        private let scanner = SensorScanner()
        private let smc = try? SMC()
        private let meter = PowerMeter()
        private let disk = DiskIOMeter()

        enum ProcessSort { case cpu, memory }

        func sample(groups: Set<SensorGroup>?, power chip: Bool, disk wantDisk: Bool, memory: Bool, processes: ProcessSort?) -> Sample {
            let sensors = scanner.read(groups: groups)
            // Whole-Mac / adapter / battery are a few cheap SMC reads; chip power (IOReport,
            // ~5 ms, and powermetrics in the service) only where a page shows it.
            var s = Sample(sensors: sensors, power: power(chip: chip), disk: wantDisk ? disk.read() : nil,
                           processes: processes == .cpu ? Self.topProcesses() : nil)
            if memory { s.memory = MemoryDetail.current() }
            if processes == .memory { s.memoryProcesses = Self.topMemory() }
            return s
        }

        private func smcWatts(_ key: String) -> Double? {
            guard let v = try? smc?.read(key).double, v.isFinite, v >= 0, v < 1000 else { return nil }
            return v
        }

        /// Sources, checked on an M5 Pro with separate CPU-only and GPU-only loads:
        /// - CPU: IOReport "CPU Energy" where it advances (M1–M4). On M5 it stays frozen without
        ///   root, so the SMC `PPMC` rail is used: it rose 23 W under CPU load and not at all under
        ///   GPU load. Intel: `PCPC` (CPU package).
        /// - GPU: IOReport "GPU Energy" (29.4 W under a Metal load). Intel: `PCPG`.
        /// - Package: SMC `PHPC`, which followed both loads and sits above CPU + GPU.
        /// - Whole Mac `PSTR`, adapter `PDTR`; battery from the battery gauge (see BatteryFlow).
        private func power(chip: Bool) -> PowerReadings {
            var p = PowerReadings()
            func v(_ w: Double?, _ source: String) -> PowerReadings.Value? { w.map { .init(watts: $0, source: source) } }
            p.system = v(smcWatts("PSTR"), "SMC PSTR")
            p.adapter = v(smcWatts("PDTR"), "SMC PDTR")
            if let flow = BatteryFlow.read() {
                p.batteryFlow = flow
                p.battery = v(abs(flow.watts), "AppleSmartBattery")
            }
            guard chip else { return p }
            if Sensors.isAppleSilicon {
                p.package = v(smcWatts("PHPC"), "SMC PHPC")
                // The fan service runs `powermetrics` while asked (root only). On M5 the CPU
                // energy counters only advance while it samples, so without the service (not
                // installed, or 0.2.0 and older) fall back to what the app can read itself.
                Self.requestPower()
                let root = Self.daemonPower()
                let rootCPU = root?.cpu.flatMap { $0 > 0.001 ? $0 : nil }
                // The app's own IOReport read (~5 ms) is only the fallback: skip it while the
                // service delivers. (Its next read after a gap just returns nil once.)
                let own = rootCPU == nil ? meter.read() : nil
                if let w = rootCPU {
                    p.cpu = v(w, "powermetrics")
                    p.clusters = root?.clusters ?? [:]
                } else if let w = own?.cpu, w > 0.001 {
                    p.cpu = v(w, "IOReport")
                    p.clusters = own?.clusters ?? [:]
                } else {
                    p.cpu = v(smcWatts("PPMC"), "SMC PPMC")
                }
                let io = rootCPU != nil ? root : own
                let label = rootCPU != nil ? "powermetrics" : "IOReport"
                p.gpu = v(io?.gpu ?? own?.gpu, label)
                if let w = io?.ane, w > 0.001 || rootCPU != nil { p.ane = v(w, label) }
                if let w = io?.dram, w > 0.001 { p.dram = v(w, label) }
            } else {
                p.cpu = v(smcWatts("PCPC"), "SMC PCPC")
                p.gpu = v(smcWatts("PCPG"), "SMC PCPG")
            }
            return p
        }

        /// Asks the fan service to keep powermetrics running (it stops 10 s after the last touch).
        static func requestPower() {
            let fm = FileManager.default
            let path = Paths.powerRequest.path
            if fm.fileExists(atPath: path) {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
            } else {
                try? fm.createDirectory(at: Paths.configDir, withIntermediateDirectories: true)
                fm.createFile(atPath: path, contents: nil)
            }
        }

        /// The fan service's latest power reading, if it's recent (it writes every 2 s).
        static func daemonPower() -> PowerBreakdown? {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            guard let data = try? Data(contentsOf: Paths.status),
                  let status = try? decoder.decode(DaemonStatus.self, from: data),
                  Date().timeIntervalSince(status.updated) < 6 else { return nil }
            return status.power
        }

        /// Top processes by CPU. An app can't read other users' (root) processes, so this
        /// asks `ps`, which is setuid root and sees all of them. ~0.1 s, only on the CPU tab.
        /// Top processes by memory. One `ps` for every process (names and resident size), then
        /// the physical footprint, Activity Monitor's "Memory", where the app may read it (its
        /// own user's processes; ~4 ms for all of them).
        static func topMemory(limit: Int = 15) -> [ProcessMemory] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-axco", "pid=,rss=,comm="]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let rows: [ProcessMemory] = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3, let pid = Int32(parts[0]), let kb = Double(parts[1]) else { return nil }
                var ri = rusage_info_v4()
                let ok = withUnsafeMutablePointer(to: &ri) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
                } == 0
                return ProcessMemory(pid: pid, name: String(parts[2]), bytes: ok ? Double(ri.ri_phys_footprint) : kb * 1024, footprint: ok)
            }
            return Array(rows.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }.prefix(limit))
        }

        static func topProcesses(limit: Int = 15) -> [ProcessUsage] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-axco", "pid=,%cpu=,comm="]   // -c: command name only, not the path
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let rows: [ProcessUsage] = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3, let pid = Int32(parts[0]), let cpu = Double(parts[1]) else { return nil }
                return ProcessUsage(pid: pid, name: String(parts[2]), cpu: cpu)
            }
            return Array(rows.filter { $0.cpu > 0 }.sorted { $0.cpu > $1.cpu }.prefix(limit))
        }
    }
}

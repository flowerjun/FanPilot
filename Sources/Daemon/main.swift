import Foundation

// fanpilotd — runs as root via launchd and drives fan 0.
// Status errors are codes (config_parse, sensor_read, fan_write:<detail>); the app localizes them.
// `fanpilotd --reset` hands the fan back to the system and exits.
//
// Two processes from one binary: launchd runs the supervisor, which runs the controller
// (`--worker`) as its child. Each watches the other, so whichever dies — even by SIGKILL or a
// crash, which no in-process handler can catch — the survivor hands the fan back to macOS.

let smc: SMC
do { smc = try SMC() } catch { FileHandle.standardError.write("SMC open failed: \(error)\n".data(using: .utf8)!); exit(1) }

func log(_ s: String) { FileHandle.standardError.write("[fanpilotd] \(s)\n".data(using: .utf8)!) }

/// Fan count and this Mac's key names, read once.
let fanKeys = FanKeys(smc: smc)
let fanCount = fanKeys.count
/// Last RPM written to each fan's F{i}Tg while in manual mode; nil means "unknown, write it".
var writtenRPM = [Double?](repeating: nil, count: fanCount)
/// Ticks since the targets were last written; re-asserted periodically in case anything else touched them.
var ticksSinceWrite = 0
let reassertEvery = 15   // × 2 s = 30 s
/// When Ftst was written. macOS takes a few seconds to release the fans after it, and mode
/// writes fail meanwhile; that isn't an error, so the controller just retries.
var unlockedAt: Date?
let unlockGrace: TimeInterval = 15

/// Every fan back to macOS control. Tries all fans even if one write fails.
func setSystemMode() {
    for i in 0..<fanCount {
        do { try fanKeys.setManual(smc, fan: i, false) } catch { log("restore auto failed on fan \(i): \(error)") }
    }
    if let unlock = fanKeys.unlock {
        do { try smc.write(unlock, value: 0) } catch { log("relock failed: \(error)") }
        unlockedAt = nil
    }
    writtenRPM = .init(repeating: nil, count: fanCount)
    stalledTicks = 0
}

/// Sleep/wake (lid close, or a lock that lets the display sleep) can reset `Ftst` on the Macs that
/// have it. macOS then owns the fans again while F{i}Md may still read 1, so nothing else looks
/// wrong: the daemon kept writing targets that were ignored and the fans stopped (0 RPM).
/// One SMC read per tick; skipped during the grace period right after unlocking.
func unlockLost() -> Bool {
    guard let key = fanKeys.unlock, let at = unlockedAt, Date().timeIntervalSince(at) >= unlockGrace else { return false }
    return (try? smc.read(key).double) != 1
}

/// Consecutive ticks a fan we drive has stayed far below its target (see `fansIgnoringTarget`).
var stalledTicks = 0
let stallLimit = 5   // × 2 s = 10 s, longer than any spin-up

/// Catch-all for any other way the firmware takes the fans back without telling us: in manual
/// mode a fan that sits under half its target for 10 s isn't obeying. Targets are clamped to at
/// least the fan's minimum, so a stopped fan never counts as obeying.
func fansIgnoringTarget(_ fans: [FanReading]) -> Bool {
    let stalled = fans.enumerated().contains { i, fan in
        guard fan.manual, let rpm = fan.rpm, i < writtenRPM.count, let target = writtenRPM[i] else { return false }
        return target >= 500 && rpm < target * 0.5
    }
    stalledTicks = stalled ? stalledTicks + 1 : 0
    return stalledTicks >= stallLimit
}

/// `rpm` is in fan 0's range; every other fan runs at the same fraction of its own range.
/// Only touches the SMC when something actually needs to change.
func setRPM(_ rpm: Double, fans: [FanReading]) throws {
    if unlockLost() {
        log("Ftst was reset (sleep/wake?); taking the fans back")
        unlockedAt = nil
    } else if fansIgnoringTarget(fans) {
        // Start the handover over from scratch: back to macOS, then take the fans again below.
        log("fans not following the target; re-taking control")
        setSystemMode()
    }
    // After a lost unlock the mode keys need writing again too, even if they still read 1.
    let retake = fanKeys.unlock != nil && unlockedAt == nil
    ticksSinceWrite += 1
    let reassert = ticksSinceWrite >= reassertEvery
    let f0 = fans[0]
    let fraction = f0.max > f0.min ? (rpm - f0.min) / (f0.max - f0.min) : 1
    for (i, fan) in fans.enumerated() {
        let target = i == 0 ? rpm : (fan.min + fraction * (fan.max - fan.min)).rounded()
        if !fan.manual || retake {
            if let unlock = fanKeys.unlock, unlockedAt == nil { try smc.write(unlock, value: 1); unlockedAt = Date() }
            try fanKeys.setManual(smc, fan: i, true); writtenRPM[i] = nil
        }
        if writtenRPM[i] != target || reassert {
            try smc.write("F\(i)Tg", value: target)
            writtenRPM[i] = target
        }
    }
    if reassert { ticksSinceWrite = 0 }
}

if CommandLine.arguments.contains("--reset") { setSystemMode(); exit(0) }

/// Step-wise or smooth curve with hysteresis so the fan doesn't flap at a boundary.
struct CurveController {
    var lastIndex: Int?
    var heldTemp: Double?

    mutating func rpm(for temp: Double, steps unsorted: [CurveStep], base: Double, hysteresis: Double, smooth: Bool = false) -> Double {
        if smooth { return smoothRPM(for: temp, steps: unsorted, base: base, hysteresis: hysteresis) }
        let steps = unsorted.sorted { $0.minTemp > $1.minTemp }   // hottest first
        var idx = steps.firstIndex { temp >= $0.minTemp } ?? steps.count
        if let last = lastIndex, last < steps.count, idx > last, temp > steps[last].minTemp - hysteresis {
            idx = last
        }
        lastIndex = idx
        return idx < steps.count ? steps[idx].rpm : base
    }

    /// Linear interpolation between steps. Rising temperatures apply at once; falling ones are
    /// held until they drop more than `hysteresis`, so the fan eases off without hunting.
    private mutating func smoothRPM(for temp: Double, steps unsorted: [CurveStep], base: Double, hysteresis: Double) -> Double {
        var t = temp
        if let held = heldTemp, temp < held {
            t = held - temp > hysteresis ? temp + hysteresis : held
        }
        heldTemp = t
        return FanConfig.curveRPM(at: t, steps: unsorted, base: base, smooth: true)
    }
}

/// CPU and GPU curves, each with its own hysteresis state; the fan follows whichever
/// demands more, so a GPU-only load still spins it up.
struct DualCurve {
    private var controllers: [TempSource: CurveController] = [:]

    /// nil when no enabled curve has a readable temperature.
    mutating func target(_ r: Readings, config: FanConfig) -> (rpm: Double, driver: TempSource)? {
        var best: (rpm: Double, driver: TempSource)?
        for sensor in TempSource.allCases where config.uses(sensor) {
            guard let temp = r.temperature(for: sensor) else { continue }
            var controller = controllers[sensor] ?? CurveController()
            let rpm = controller.rpm(for: temp, steps: config.steps(for: sensor), base: config.baseRPM, hysteresis: max(0, config.hysteresis), smooth: config.smooth)
            controllers[sensor] = controller
            if best == nil || rpm > best!.rpm { best = (rpm, sensor) }
        }
        return best
    }
}


/// Re-parses config.json only when its modification date changes.
struct ConfigCache {
    private var stamp: Date??   // outer nil = never loaded; inner nil = file absent
    private var config: FanConfig?

    mutating func current() -> FanConfig? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: Paths.config.path))?[.modificationDate] as? Date
        if let stamp, stamp == mtime { return config }
        stamp = .some(mtime)
        config = ConfigStore.load()
        return config
    }
}

var sensors: Sensors!   // created in the controller only; the supervisor never reads sensors
var curves = DualCurve()
var configCache = ConfigCache()
var lastConfig: FanConfig?
var manualActive = false
/// The first tick also clears manual mode left behind by an earlier daemon that couldn't clean
/// up. After that, fans someone else put in manual mode (another fan tool) are left alone.
var firstTick = true
/// True while this daemon may hold any fan: it set manual mode, or wrote `Ftst` even if the
/// mode writes that followed failed (macOS releasing the fans), which still needs undoing.
func holdingFans(_ r: Readings) -> Bool { manualActive || unlockedAt != nil || (firstTick && r.manual) }

let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()

func writeStatus(_ s: DaemonStatus) {
    // Root's umask leaves the new file 0644, which is what the app needs to read it.
    try? encoder.encode(s).write(to: Paths.status, options: .atomic)
}

// MARK: - Chip power

/// CPU / GPU / Neural Engine watts from `powermetrics`, run only while the app asks for them
/// (Monitor detail tabs open). Apple Silicon's CPU energy counters only advance while
/// powermetrics samples, even for root, so reading IOReport directly gives 0 W on M5.
/// About 1 % CPU while running; stopped 10 s after the app stops asking.
final class PowerMetrics {
    private var process: Process?
    private var output: FileHandle?
    private var buffer = Data()
    private let lock = NSLock()
    private var latest: (time: Date, power: PowerBreakdown)?

    var running: Bool { process?.isRunning == true }

    func start() {
        guard !running, FileManager.default.isExecutableFile(atPath: "/usr/bin/powermetrics") else { return }
        output?.readabilityHandler = nil   // a previous run that exited on its own
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/powermetrics")
        p.arguments = ["--samplers", "cpu_power,gpu_power,ane_power", "-i", "2000", "-f", "plist"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        // At end of file (powermetrics exited) the handler is called again and again with empty
        // data until it is removed: left in place it spins a core at 100 % (0.2.1–0.2.5).
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            self?.consume(data)
        }
        buffer = Data()
        guard (try? p.run()) != nil else { out.fileHandleForReading.readabilityHandler = nil; return }
        process = p
        output = out.fileHandleForReading
    }

    func stop() {
        output?.readabilityHandler = nil
        try? output?.close()
        output = nil
        process?.terminate()
        process = nil
        lock.lock(); latest = nil; lock.unlock()
    }

    /// Latest sample, if it's recent.
    var power: PowerBreakdown? {
        lock.lock(); defer { lock.unlock() }
        guard let l = latest, Date().timeIntervalSince(l.time) < 6 else { return nil }
        return l.power
    }

    /// powermetrics separates plist documents with a NUL byte.
    private func consume(_ data: Data) {
        buffer.append(data)
        while let nul = buffer.firstIndex(of: 0) {
            let doc = buffer[buffer.startIndex..<nul]
            buffer = Data(buffer[buffer.index(after: nul)...])
            guard let plist = try? PropertyListSerialization.propertyList(from: Data(doc), format: nil) as? [String: Any],
                  let cpu = plist["processor"] as? [String: Any] else { continue }
            func watts(_ key: String) -> Double? {
                (cpu[key] as? NSNumber).map { $0.doubleValue / 1000 }.flatMap { $0 >= 0 && $0 < 500 ? $0 : nil }
            }
            var p = PowerBreakdown()
            p.cpu = watts("cpu_power")
            p.gpu = watts("gpu_power")
            p.ane = watts("ane_power")
            lock.lock(); latest = (Date(), p); lock.unlock()
        }
        if buffer.count > 4_000_000 { buffer = Data() }   // never grow without bound on garbage
    }
}

let powerMetrics: PowerMetrics? = Sensors.isAppleSilicon ? PowerMetrics() : nil

/// The app touches this file while it shows chip power.
func powerWanted() -> Bool {
    guard let m = (try? FileManager.default.attributesOfItem(atPath: Paths.powerRequest.path))?[.modificationDate] as? Date else { return false }
    return Date().timeIntervalSince(m) < 10
}

func tick() {
    defer { firstTick = false }
    let r = sensors.read()
    if let pm = powerMetrics {
        if powerWanted() { pm.start() } else if pm.running { pm.stop() }
    }
    let power = powerMetrics?.power
    guard let loaded = configCache.current() else {
        // Unreadable config: never guess, give control back to the firmware.
        if holdingFans(r) { setSystemMode(); manualActive = false }
        writeStatus(DaemonStatus(updated: Date(), mode: .system, temperature: nil, targetRPM: nil, driver: nil, emergency: false, error: "config_parse", restoredToAuto: nil, readings: r, power: power))
        return
    }
    if loaded != lastConfig { curves = DualCurve(); lastConfig = loaded }

    // Timed CUSTOM/CONSTANT: past revertAt the fan belongs to macOS again. The daemon can't
    // rewrite the user's config, so it runs AUTO and flags it; the app then saves mode = system.
    let restored = loaded.mode != .system && (loaded.revertAt.map { Date() >= $0 } ?? false)
    var config = loaded
    if restored { config.mode = .system }

    let temp = r.temperature(for: config.source)
    var target: Double?
    var driver: TempSource?
    var problem: String?
    switch config.mode {
    case .system:
        target = nil
    case .fixed:
        target = config.fixedRPM
    case .curve:
        if let t = curves.target(r, config: config) { target = t.rpm; driver = t.driver } else { problem = "sensor_read" }
    }

    let hottest = [r.cpuAverage, r.gpuAverage].compactMap { $0 }.max() ?? 0
    // Never later than 110 °C, whatever config.json says.
    let emergency = config.mode != .system && hottest >= min(config.emergencyTemp, FanConfig.emergencyLimit)
    if emergency { target = r.fanMax }

    if let t = target {
        let clamped = min(max(t, r.fanMin), r.fanMax)
        let fans = r.fans ?? [FanReading(rpm: r.fanRPM, min: r.fanMin, max: r.fanMax, manual: r.manual)]
        if fanCount == 0 { problem = "no_fan"; target = nil }
        else {
            do { try setRPM(clamped, fans: fans); manualActive = true; target = clamped }
            catch where unlockedAt.map({ Date().timeIntervalSince($0) < unlockGrace }) ?? false {
                writtenRPM = .init(repeating: nil, count: fanCount)   // macOS still releasing; retry next tick
            }
            catch { problem = "fan_write:\(error)"; setSystemMode(); manualActive = false; target = nil }
        }
    } else if holdingFans(r) {   // (1) also covers an Ftst write whose mode writes never landed
        setSystemMode(); manualActive = false
    }

    writeStatus(DaemonStatus(updated: Date(), mode: config.mode, temperature: temp, targetRPM: target, driver: driver, emergency: emergency, error: problem, restoredToAuto: restored ? true : nil, readings: r, power: power))
}

// MARK: - Processes

var keepAlive: [AnyObject] = []   // dispatch sources must outlive the setup functions
var childWatch: DispatchSourceProcess?   // the running controller's exit watch

/// SIGTERM/SIGINT/SIGHUP (shutdown, uninstall, launchctl stop) run `handler` and exit.
func onTerminationSignal(_ handler: @escaping (Int32) -> Void) {
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { handler(sig); exit(0) }
        src.resume()
        keepAlive.append(src)
    }
}

func describe(_ status: Int32) -> String {
    let sig = status & 0x7f
    return sig == 0 ? "exit \((status >> 8) & 0xff)" : "signal \(sig)"
}

/// The controller: runs the fan loop and dies with its supervisor.
func runWorker() -> Never {
    let parent = getppid()
    let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    parentWatch.setEventHandler { setSystemMode(); powerMetrics?.stop(); log("supervisor gone, fan returned to system"); exit(0) }
    parentWatch.resume()
    keepAlive.append(parentWatch)
    if parent == 1 || getppid() != parent { setSystemMode(); exit(0) }   // orphaned before the watch was armed

    onTerminationSignal { sig in setSystemMode(); powerMetrics?.stop(); log("controller got signal \(sig), fan returned to system") }

    sensors = Sensors(smc: smc)
    let timer = DispatchSource.makeTimerSource(queue: .main)
    // Leeway lets the kernel coalesce our wakeups with other work.
    timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(300))
    timer.setEventHandler(handler: tick)
    timer.resume()
    keepAlive.append(timer)
    log("controller started (pid \(getpid()))")
    dispatchMain()
}

/// The supervisor: launchd's process. Starts the controller, resets the fan to macOS control the
/// moment it exits for any reason, and restarts it (backing off if it keeps crashing).
func runSupervisor() -> Never {
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var child: pid_t = 0
    var startedAt = Date()
    var restartDelay = 2.0

    func spawn() {
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("--worker"), nil]
        defer { argv.forEach { free($0) } }
        let rc = posix_spawn(&pid, path, nil, nil, &argv, environ)
        guard rc == 0 else {
            log("could not start controller (\(rc)); fan stays with macOS, retrying")
            setSystemMode()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { spawn() }
            return
        }
        child = pid
        startedAt = Date()

        var handled = false
        func exited(_ status: Int32) {
            guard !handled else { return }
            handled = true
            child = 0
            setSystemMode()
            // Quick deaths mean something is wrong: back off (2 → 4 → … → 30 s), staying in AUTO meanwhile.
            restartDelay = Date().timeIntervalSince(startedAt) < 30 ? min(restartDelay * 2, 30) : 2
            log("controller exited (\(describe(status))), fan returned to system; restarting in \(Int(restartDelay)) s")
            DispatchQueue.main.asyncAfter(deadline: .now() + restartDelay) { spawn() }
        }
        let watch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        watch.setEventHandler {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            watch.cancel()
            exited(status)
        }
        watch.resume()
        childWatch = watch   // replaces the previous controller's (cancelled) watch
        // It may have died before the watch was armed.
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid { watch.cancel(); exited(status) }
    }

    onTerminationSignal { sig in
        if child > 0 { kill(child, SIGTERM) }
        setSystemMode()
        try? FileManager.default.removeItem(at: Paths.status)
        log("signal \(sig), fan returned to system")
    }
    log("supervisor started (pid \(getpid()))")
    spawn()
    dispatchMain()
}

if CommandLine.arguments.contains("--worker") { runWorker() } else { runSupervisor() }

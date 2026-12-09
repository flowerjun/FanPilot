import SwiftUI

/// The Monitor tab: sub-tabs across the top, then the chosen page.
struct MonitorRoot: View {
    @ObservedObject var live: LiveState
    @ObservedObject var monitor: DeepMonitor
    let config: FanConfig
    let unit: TempUnit
    let language: AppLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(tr("모니터", "Monitor"), selection: $monitor.section) {
                ForEach(MonitorSection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch monitor.section {
            case .overview: MonitorView(live: live, config: config, unit: unit, language: language)
            case .cpu: CPUDetail(live: live, monitor: monitor, unit: unit)
            case .gpu: GPUDetail(live: live, monitor: monitor, unit: unit)
            case .memory: MemoryDetailView(monitor: monitor)
            case .storage: StorageDetail(live: live, monitor: monitor, unit: unit)
            case .power: PowerDetail(monitor: monitor)
            case .sensors: SensorList(monitor: monitor, unit: unit)
            }
        }
        .onAppear { monitor.appeared() }
        .onDisappear { monitor.disappeared() }
    }
}

// MARK: - Shared pieces

/// Big-number row at the top of each detail page.
private struct StatRow: View {
    let items: [(String, String, Color)]

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(items.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Text(items[i].0).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    Text(items[i].1).font(.system(.title3, design: .rounded).monospacedDigit()).bold().foregroundStyle(items[i].2)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private func watts(_ v: Double?) -> String { v.map { String(format: $0 < 10 ? "%.2f W" : "%.1f W", $0) } ?? "--" }

/// "x minutes ago … now" chart over a DeepMonitor / LiveState window.
private struct TimeChart: View {
    let title: String
    let unitLabel: String
    let series: [LineChart.Series]
    let span: Double          // minutes shown
    var yRange: ClosedRange<Double>? = nil

    var body: some View {
        let ys = series.flatMap { $0.points.map(\.y) }
        let hi = yRange?.upperBound ?? max(1, ((ys.max() ?? 1) * 1.15).rounded(.up))
        let lo = yRange?.lowerBound ?? 0
        let r = lo...max(hi, lo + 1)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(title).font(.caption.bold())
                Text(unitLabel).font(.caption2).foregroundStyle(.secondary)
            }
            LineChart(series: series, xRange: -span...0, yRange: r,
                      xLabels: [(-span, tr("\(Int(span))분 전", "-\(Int(span))m")), (0, tr("지금", "now"))],
                      yLabels: Self.labels(r))
                .frame(height: 66)
        }
    }

    private static func labels(_ r: ClosedRange<Double>) -> [(Double, String)] {
        var ticks = CurvePreview.ticks(r, count: 3)
        if !ticks.contains(r.lowerBound) { ticks.insert(r.lowerBound, at: 0) }
        return ticks.map { ($0, "\(Int($0))") }
    }

    static func points<S>(_ samples: [S], time: (S) -> Date, value: (S) -> Double?) -> [(x: Double, y: Double)] {
        guard let now = samples.last.map(time) else { return [] }
        return samples.compactMap { s in value(s).map { (x: time(s).timeIntervalSince(now) / 60, y: $0) } }
    }
}

private struct Legend: View {
    let items: [(String, Color)]
    var body: some View {
        HStack(spacing: 10) {
            ForEach(items.indices, id: \.self) { i in
                HStack(spacing: 3) { Circle().fill(items[i].1).frame(width: 6, height: 6); Text(items[i].0) }
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

// MARK: - CPU

struct CPUDetail: View {
    @ObservedObject var live: LiveState
    @ObservedObject var monitor: DeepMonitor
    let unit: TempUnit

    var body: some View {
        let cpuSensors = monitor.sensors.filter { $0.group == .cpu && $0.kind == .temperature }
        let hottest = cpuSensors.max { $0.value < $1.value }
        VStack(alignment: .leading, spacing: 10) {
            StatRow(items: [
                (tr("평균 (팬 제어 기준)", "Average (fan control)"), unit.text(live.readings.cpuAverage, decimals: 1), .primary),
                (tr("최고 센서", "Hottest sensor"), unit.text(hottest?.value, decimals: 1), hottest.map { TempTint.color($0.value) } ?? .primary),
                (tr("사용률", "Load"), Format.percent(live.cpuUsage), .primary),
                (tr("전력", "Power"), watts(monitor.power.cpu?.watts), .primary),
            ])
            Text(tr("평균은 팬 제어 서비스가 곡선에 쓰는 값과 같습니다(모든 CPU 코어 센서의 평균, 순간적으로 튀는 값은 걸러냄).",
                    "The average is exactly what the fan service feeds the curve (all CPU core sensors, one-tick spikes filtered)."))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            ForEach(CoreCluster.all) { cluster in
                clusterCard(cluster, sensors: cpuSensors.filter { CoreCluster.level(ofTemperatureKey: $0.id) == cluster.level })
            }

            processCard

            let h = live.history
            TimeChart(title: tr("CPU 온도", "CPU temperature"), unitLabel: unit.symbol,
                      series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.cpu.map(unit.show) }), color: .accentColor)],
                      span: 10, yRange: HistoryCharts.padded(h.compactMap(\.cpu).map(unit.show), minSpan: 10))
            TimeChart(title: tr("CPU 전력", "CPU power"), unitLabel: "W",
                      series: [.init(points: TimeChart.points(monitor.history, time: \.time, value: \.cpuW), color: .orange)], span: 5)
            if let src = monitor.power.cpu?.source {
                Text(tr("전력 출처: ", "Power source: ") + src).font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func clusterCard(_ c: CoreCluster, sensors: [SensorReading]) -> some View {
        let values = sensors.map(\.value)
        let avg = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        let cores = CoreCluster.coreIndices(level: c.level).filter { $0 < live.coreUsage.count }
        let loads = cores.map { live.coreUsage[$0] }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(c.title) ×\(c.cores)").font(.caption.bold())
                Spacer()
                if let w = monitor.power.clusters[c.level] { Text(watts(w)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            HStack(spacing: 14) {
                labeled(tr("평균", "Avg"), unit.text(avg, decimals: 1))
                labeled(tr("최고", "Max"), unit.text(values.max(), decimals: 1))
                labeled(tr("사용률", "Load"), Format.percent(loads.isEmpty ? nil : loads.reduce(0, +) / Double(loads.count)))
            }
            // Per-core load: macOS reports it per core; temperature it does not (see below).
            if !loads.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), alignment: .leading, spacing: 4) {
                    ForEach(cores.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 2) {
                                Text(tr("코어 \(cores[i] + 1)", "Core \(cores[i] + 1)")).foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(Format.percent(loads[i])).monospacedDigit()
                            }
                            .font(.system(size: 9))
                            UsageBar(fraction: loads[i] / 100, color: UsageBar.loadColor(loads[i]), height: 4)
                        }
                    }
                }
            }
            if !sensors.isEmpty {
                Text(tr("센서별 온도 (\(sensors.count)개)", "Per-sensor temperature (\(sensors.count))"))
                    .font(.caption2).foregroundStyle(.secondary)
                SensorGrid(items: sensors.sorted { $0.id < $1.id }, unit: unit)
            }
        }
        .card()
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 9)).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().bold())
        }
    }

    private var processCard: some View {
        let top = monitor.processes
        let peak = max(100, top.first?.cpu ?? 100)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr("CPU를 많이 쓰는 프로세스", "Top processes by CPU")).font(.caption.bold())
                Spacer()
                Text(tr("100% = 코어 1개", "100% = one core")).font(.caption2).foregroundStyle(.secondary)
            }
            if top.isEmpty {
                Text(tr("읽는 중…", "Reading…")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(top) { p in
                HStack(spacing: 6) {
                    Text(p.name).lineLimit(1).truncationMode(.tail)
                    Text(verbatim: "\(p.pid)").foregroundStyle(.tertiary)
                    Spacer(minLength: 4)
                    UsageBar(fraction: p.cpu / peak, color: UsageBar.loadColor(min(p.cpu, 100)), height: 4).frame(width: 60)
                    Text(String(format: "%.1f%%", p.cpu)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                .font(.system(size: 10))
            }
        }
        .card()
    }
}

// MARK: - GPU

struct GPUDetail: View {
    @ObservedObject var live: LiveState
    @ObservedObject var monitor: DeepMonitor
    let unit: TempUnit

    var body: some View {
        let gpuSensors = monitor.sensors.filter { $0.group == .gpu && $0.kind == .temperature }
        VStack(alignment: .leading, spacing: 10) {
            StatRow(items: [
                (tr("평균", "Average"), unit.text(live.readings.gpuAverage, decimals: 1), .primary),
                (tr("최고 센서", "Hottest sensor"), unit.text(gpuSensors.map(\.value).max(), decimals: 1), .primary),
                (tr("사용률", "Load"), Format.percent(live.gpuUsage), .primary),
                (tr("전력", "Power"), watts(monitor.power.gpu?.watts), .primary),
            ])
            if let cores = ChipInfo.current.gpuCores {
                Text(tr("GPU \(cores)코어", "\(cores)-core GPU")).font(.caption).foregroundStyle(.secondary)
            }
            let h = live.history
            TimeChart(title: tr("GPU 온도", "GPU temperature"), unitLabel: unit.symbol,
                      series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.gpu.map(unit.show) }), color: .purple)],
                      span: 10, yRange: HistoryCharts.padded(h.compactMap(\.gpu).map(unit.show), minSpan: 10))
            TimeChart(title: tr("GPU 사용률", "GPU load"), unitLabel: "%",
                      series: [.init(points: TimeChart.points(h, time: \.time, value: \.gpuUsage), color: .purple)], span: 10, yRange: 0...100)
            TimeChart(title: tr("GPU 전력", "GPU power"), unitLabel: "W",
                      series: [.init(points: TimeChart.points(monitor.history, time: \.time, value: \.gpuW), color: .orange)], span: 5)
            if !gpuSensors.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("센서별 온도 (\(gpuSensors.count)개)", "Per-sensor temperature (\(gpuSensors.count))")).font(.caption.bold())
                    SensorGrid(items: gpuSensors.sorted { $0.id < $1.id }, unit: unit)
                }
                .card()
            }
        }
    }
}

// MARK: - Storage

struct StorageDetail: View {
    @ObservedObject var live: LiveState
    @ObservedObject var monitor: DeepMonitor
    let unit: TempUnit

    private static func rate(_ bps: Double?) -> String {
        guard let b = bps else { return "--" }
        let mb = b / 1_048_576
        return mb >= 100 ? String(format: "%.0f MB/s", mb) : mb >= 1 ? String(format: "%.1f MB/s", mb) : String(format: "%.0f KB/s", b / 1024)
    }

    var body: some View {
        let temps = monitor.sensors.filter { $0.group == .storage && $0.kind == .temperature }
        let disk = live.disk
        VStack(alignment: .leading, spacing: 10) {
            StatRow(items: [
                (tr("SSD 온도", "SSD temp"), unit.text(temps.map(\.value).max(), decimals: 1), temps.map(\.value).max().map(TempTint.color) ?? .primary),
                (tr("읽기", "Read"), Self.rate(monitor.diskIO?.read), .primary),
                (tr("쓰기", "Write"), Self.rate(monitor.diskIO?.write), .primary),
            ])
            if let d = disk {
                let used = 1 - d.available / max(d.total, 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(tr("시동 디스크", "Startup disk")).font(.caption.bold())
                        Spacer()
                        Text(tr("\(Int(used * 100))% 사용", "\(Int(used * 100))% used")).font(.caption).foregroundStyle(.secondary)
                    }
                    UsageBar(fraction: used, color: .accentColor)
                    Text(Format.gigabytes(d.available) + tr(" 남음 / 전체 ", " free of ") + Format.gigabytes(d.total))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .card()
            }
            if !temps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("SSD 센서", "SSD sensors")).font(.caption.bold())
                    SensorGrid(items: temps, unit: unit)
                }
                .card()
            } else {
                Text(tr("이 Mac은 SSD 온도를 알려 주지 않습니다.", "This Mac doesn't report an SSD temperature."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            let h = monitor.history
            TimeChart(title: tr("SSD 온도", "SSD temperature"), unitLabel: unit.symbol,
                      series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.ssdTemp.map(unit.show) }), color: .teal)],
                      span: 5, yRange: HistoryCharts.padded(h.compactMap(\.ssdTemp).map(unit.show), minSpan: 10))
            Legend(items: [(tr("읽기", "Read"), .accentColor), (tr("쓰기", "Write"), .orange)])
            TimeChart(title: tr("디스크 처리량", "Disk throughput"), unitLabel: "MB/s",
                      series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.readBps.map { $0 / 1_048_576 } }), color: .accentColor),
                               .init(points: TimeChart.points(h, time: \.time, value: { $0.writeBps.map { $0 / 1_048_576 } }), color: .orange)],
                      span: 5)
            Text(tr("처리량은 연결된 모든 디스크(외장 포함)의 합계입니다.", "Throughput is the total over all disks, external ones included."))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Memory

struct MemoryDetailView: View {
    @ObservedObject var monitor: DeepMonitor

    private static func size(_ bytes: Double) -> String {
        bytes < 1_000 * 1_048_576 ? String(format: "%.0f MB", bytes / 1_048_576) : Format.gigabytes(bytes)
    }

    private static func pressure(_ level: Int) -> (String, Color) {
        switch level {
        case 4: return (tr("위험", "Critical"), .red)
        case 2: return (tr("경고", "Warning"), .yellow)
        case 1: return (tr("정상", "Normal"), .green)
        default: return ("--", .secondary)
        }
    }

    var body: some View {
        let m = monitor.memory
        let u = m?.usage
        let total = u?.total ?? MemoryUsage.physical
        let p = Self.pressure(m?.pressure ?? 0)
        VStack(alignment: .leading, spacing: 10) {
            StatRow(items: [
                (tr("사용 중", "Used"), u.map { Self.size($0.used) } ?? "--", .primary),
                (tr("사용률", "Usage"), u.map { "\(Int(($0.used / max(total, 1) * 100).rounded()))%" } ?? "--", .primary),
                (tr("압력", "Pressure"), p.0, p.1),
                (tr("스왑", "Swap"), m.map { Self.size($0.swapUsed) } ?? "--", .primary),
            ])
            if let u {
                breakdown(u)
            }
            let h = monitor.history
            let gb = 1_073_741_824.0
            Legend(items: [(tr("사용 중", "Used"), .accentColor), (tr("압축", "Compressed"), .orange)])
            TimeChart(title: tr("메모리 사용량", "Memory used"), unitLabel: "GB",
                      series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.memUsed.map { $0 / gb } }), color: .accentColor),
                               .init(points: TimeChart.points(h, time: \.time, value: { $0.memCompressed.map { $0 / gb } }), color: .orange)],
                      span: 5, yRange: 0...(total / gb).rounded(.up))
            if h.contains(where: { ($0.swapUsed ?? 0) > 0 }) {
                TimeChart(title: tr("스왑 사용량", "Swap used"), unitLabel: "GB",
                          series: [.init(points: TimeChart.points(h, time: \.time, value: { $0.swapUsed.map { $0 / gb } }), color: .red)], span: 5)
            }
            processCard
        }
    }

    private func breakdown(_ u: MemoryUsage) -> some View {
        let free = max(0, u.total - u.used - u.cached)
        let parts: [(String, Double, Color, String)] = [
            (tr("앱 메모리", "App memory"), u.app, .accentColor, tr("앱이 쓰는 메모리", "Used by apps")),
            (tr("와이어드", "Wired"), u.wired, .purple, tr("시스템이 고정해 둔 메모리", "Kept in place by the system")),
            (tr("압축", "Compressed"), u.compressed, .orange, tr("압축해서 보관 중인 메모리", "Compressed to save space")),
            (tr("캐시", "Cached"), u.cached, .gray, tr("필요하면 바로 비우는 파일 캐시", "File cache, freed when needed")),
        ]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("메모리 구성", "Memory breakdown")).font(.caption.bold())
                Spacer()
                Text(tr("전체 ", "Total ") + Format.gigabytes(u.total)).font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { g in
                HStack(spacing: 1) {
                    ForEach(parts.indices, id: \.self) { i in
                        Rectangle().fill(parts[i].2).frame(width: max(0, g.size.width * parts[i].1 / max(u.total, 1) - 1))
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 8)
            .background(Color.secondary.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            ForEach(parts.indices, id: \.self) { i in
                HStack(spacing: 6) {
                    Circle().fill(parts[i].2).frame(width: 6, height: 6)
                    Text(parts[i].0).font(.caption)
                    Text(parts[i].3).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.size(parts[i].1)).font(.caption.monospacedDigit())
                }
            }
            HStack(spacing: 6) {
                Circle().strokeBorder(Color.secondary, lineWidth: 1).frame(width: 6, height: 6)
                Text(tr("여유", "Free")).font(.caption)
                Spacer(minLength: 4)
                Text(Self.size(free)).font(.caption.monospacedDigit())
            }
            Text(tr("사용 중 = 앱 메모리 + 와이어드 + 압축 (활성 상태 보기와 같은 계산)", "Used = app + wired + compressed, as in Activity Monitor"))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .card()
    }

    private var processCard: some View {
        let top = monitor.memoryProcesses
        let peak = max(1, top.first?.bytes ?? 1)
        return VStack(alignment: .leading, spacing: 4) {
            Text(tr("메모리를 많이 쓰는 프로세스", "Top processes by memory")).font(.caption.bold())
            if top.isEmpty {
                Text(tr("읽는 중…", "Reading…")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(top) { p in
                HStack(spacing: 6) {
                    Text(p.name + (p.footprint ? "" : " *")).lineLimit(1).truncationMode(.tail)
                    Text(verbatim: "\(p.pid)").foregroundStyle(.tertiary)
                    Spacer(minLength: 4)
                    UsageBar(fraction: p.bytes / peak, color: .accentColor, height: 4).frame(width: 60)
                    Text(Self.size(p.bytes)).monospacedDigit().frame(width: 56, alignment: .trailing)
                }
                .font(.system(size: 10))
            }
            if top.contains(where: { !$0.footprint }) {
                Text(tr("* 시스템 프로세스는 상주 메모리로 표시합니다.", "* System processes show resident memory."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .card()
    }
}

// MARK: - Power

struct PowerDetail: View {
    @ObservedObject var monitor: DeepMonitor

    var body: some View {
        let p = monitor.power
        VStack(alignment: .leading, spacing: 10) {
            StatRow(items: [
                (tr("Mac 전체", "Whole Mac"), watts(p.system?.watts), .primary),
                (tr("칩 패키지", "Chip package"), watts(p.package?.watts), .primary),
                ("CPU", watts(p.cpu?.watts), .primary),
                ("GPU", watts(p.gpu?.watts), .primary),
            ])
            VStack(alignment: .leading, spacing: 3) {
                row(tr("Mac 전체 소비 전력", "Whole-Mac draw"), p.system, tr("메뉴 막대에 표시되는 값", "the menu bar value"))
                if p.batteryFlow != nil {
                    row(tr("전원 어댑터 입력", "Adapter input"), p.adapter, tr("콘센트에서 끌어오는 전력 (충전 포함)", "drawn from the wall, charging included"))
                } else {
                    row(tr("전원 입력", "Power input"), p.adapter, tr("콘센트에서 끌어오는 전력", "drawn from the wall"))
                }
                if let flow = p.batteryFlow {
                    row(tr("배터리", "Battery"), p.battery,
                        abs(flow.watts) < 0.05
                            ? (flow.onAdapter ? tr("사용 안 함, 전원 어댑터로 동작 중", "Not in use, running on the adapter") : tr("사용 안 함", "Not in use"))
                            : flow.watts > 0 ? tr("충전 중", "Charging") : tr("배터리에서 공급 중", "Supplying the Mac"))
                }
                Divider()
                row(tr("칩 패키지 (SoC)", "Chip package (SoC)"), p.package, tr("CPU + GPU + 칩의 나머지", "CPU + GPU + the rest of the chip"))
                row("CPU", p.cpu, nil)
                ForEach(CoreCluster.all) { c in
                    if let w = p.clusters[c.level] { row("  " + c.title, .init(watts: w, source: "IOReport"), nil) }
                }
                row("GPU", p.gpu, nil)
                row(tr("뉴럴 엔진 (ANE)", "Neural Engine"), p.ane, nil)
                row(tr("메모리 (DRAM)", "Memory (DRAM)"), p.dram, nil)
            }
            .card()
            let h = monitor.history
            Legend(items: [(tr("Mac 전체", "Whole Mac"), .accentColor), (tr("패키지", "Package"), .purple), ("CPU", .orange), ("GPU", .green)])
            TimeChart(title: tr("전력", "Power"), unitLabel: "W", series: [
                .init(points: TimeChart.points(h, time: \.time, value: \.systemW), color: .accentColor),
                .init(points: TimeChart.points(h, time: \.time, value: \.packageW), color: .purple),
                .init(points: TimeChart.points(h, time: \.time, value: \.cpuW), color: .orange),
                .init(points: TimeChart.points(h, time: \.time, value: \.gpuW), color: .green),
            ], span: 5)
            Text(tr("Apple은 Apple Silicon의 TDP를 공개하지 않습니다. 여기 값은 지금 실제로 쓰고 있는 전력입니다.",
                    "Apple doesn't publish a TDP for Apple Silicon; these are the watts actually drawn right now."))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func row(_ title: String, _ v: PowerReadings.Value?, _ note: String?) -> some View {
        if let v {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.callout)
                    if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer()
                Text(v.source).font(.caption2).foregroundStyle(.tertiary)
                Text(watts(v.watts)).font(.callout.monospacedDigit().bold()).frame(width: 64, alignment: .trailing)
            }
        }
    }
}

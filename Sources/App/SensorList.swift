import SwiftUI

/// Sensors sub-tab: every temperature, power, voltage and current reading this Mac exposes,
/// grouped by part (what TG Pro / iStat Menus list).
struct SensorList: View {
    @ObservedObject var monitor: DeepMonitor
    let unit: TempUnit

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(tr("종류", "Kind"), selection: $monitor.sensorKind) {
                ForEach(SensorKind.allCases, id: \.self) { k in
                    Text(k.title + " \(monitor.sensors.filter { $0.kind == k }.count)").tag(k)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            let rows = monitor.sensors.filter { $0.kind == monitor.sensorKind }
            if rows.isEmpty {
                Text(monitor.sensors.isEmpty ? tr("센서를 읽는 중…", "Reading sensors…") : tr("이 Mac에서 읽을 수 있는 항목이 없습니다", "Nothing to read on this Mac"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(SensorGroup.allCases, id: \.self) { g in
                let items = rows.filter { $0.group == g }
                if !items.isEmpty { group(g, items) }
            }
            Text(tr("이름이 붙은 항목은 실제 값으로 의미를 확인한 센서입니다. 나머지는 Apple이 공개하지 않은 SMC 키를 그대로 보여 줍니다.",
                    "Named entries were verified against real values; the rest are undocumented SMC keys shown as-is."))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func text(_ v: Double, _ kind: SensorKind, _ unit: TempUnit) -> String {
        switch kind {
        case .temperature: return unit.text(v, decimals: 1)
        case .power: return String(format: v < 10 ? "%.2f W" : "%.1f W", v)
        case .voltage: return String(format: "%.3f V", v)
        case .current: return String(format: "%.3f A", v)
        }
    }

    private func group(_ g: SensorGroup, _ items: [SensorReading]) -> some View {
        let open = monitor.expanded.contains(g)
        let kind = monitor.sensorKind
        let values = items.map(\.value)
        let peak = values.max() ?? 0
        let avg = values.reduce(0, +) / Double(max(values.count, 1))
        let summary = kind == .temperature && items.count > 1
            ? tr("평균 ", "avg ") + Self.text(avg, kind, unit) + " · " + tr("최고 ", "max ") + Self.text(peak, kind, unit)
            : (items.count > 1 ? tr("최대 ", "max ") : "") + Self.text(peak, kind, unit)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                if open { monitor.expanded.remove(g) } else { monitor.expanded.insert(g) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0)).font(.system(size: 8))
                    Text(g.title).font(.caption.bold())
                    Text("\(items.count)").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(summary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                let sorted = items.filter { $0.name != nil } + items.filter { $0.name == nil }.sorted { $0.id < $1.id }
                SensorGrid(items: sorted, unit: unit)
                    .padding(.leading, 12)
            }
        }
        .card()
    }
}

/// Two-column list of readings: name (or raw key), then the value.
struct SensorGrid: View {
    let items: [SensorReading]
    let unit: TempUnit

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], alignment: .leading, spacing: 2) {
            ForEach(items) { r in
                HStack(spacing: 4) {
                    Text(r.label).lineLimit(1).truncationMode(.middle)
                    if r.name != nil { Text(r.key).foregroundStyle(.tertiary).lineLimit(1) }
                    Spacer(minLength: 2)
                    Text(SensorList.text(r.value, r.kind, unit)).monospacedDigit()
                        .foregroundStyle(r.kind == .temperature ? TempTint.color(r.value) : .primary)
                }
                .font(.system(size: 10))
            }
        }
    }
}

/// Temperature → text tint, using the same tiers as the menu bar (Appearance settings).
@MainActor enum TempTint {
    static var steps = AppModel.loadTempColorSteps()

    static func color(_ c: Double) -> Color {
        steps.filter { c >= $0.minTemp }.max { $0.minTemp < $1.minTemp }.map { Color(nsColor: $0.color) } ?? .primary
    }
}

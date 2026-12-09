import Charts
import SwiftUI

/// The Mac's AI usage panel, read-only: spend for the last 30, 90 or 360
/// days, a chart of it by day and project, and the table by project.
struct AgendaUsagePanel: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let summary: AgendaUsageSummary?
    @AppStorage("AgendaUsageWindowDays") private var days = 30

    var body: some View {
        NavigationStack {
            content
                .background(AgendaPalette.background)
                .navigationTitle("AI usage")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder
    private var content: some View {
        if let summary, summary.enabled, let window = summary.windows?[String(days)] {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Picker("Days shown", selection: $days) {
                        ForEach([30, 90, 360], id: \.self) { Text("\($0) days").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("usage-span")
                    hero(window)
                    AgendaUsageChart(summary: summary, days: days, dark: colorScheme == .dark)
                    table(window, colors: AgendaUsageColors(summary: summary, days: days, dark: colorScheme == .dark))
                    footer(summary)
                }
                .padding(18)
            }
            .accessibilityIdentifier("usage-panel")
        } else {
            ContentUnavailableView {
                Label("No AI usage yet", systemImage: "chart.bar")
            } description: {
                Text(emptyText)
            }
            .accessibilityIdentifier("usage-empty")
        }
    }

    private var emptyText: String {
        guard let summary else {
            return "Usage appears here once the Mac has sent it. Open Agenda on the Mac to sync."
        }
        if !summary.enabled {
            return "AI usage tracking is off on the Mac. Turn it on in the Mac's AI usage panel."
        }
        return "The Mac hasn't sent this range yet."
    }

    private func rangeText(_ window: AgendaUsageSummary.Window) -> String {
        guard let first = AgendaUsageDay.date(window.since), let last = AgendaUsageDay.date(window.until)
        else { return "\(window.since) – \(window.until)" }
        let sameYear = Calendar.current.component(.year, from: first) == Calendar.current.component(.year, from: last)
            && Calendar.current.component(.year, from: last) == Calendar.current.component(.year, from: Date())
        let style: Date.FormatStyle = sameYear
            ? .dateTime.month(.abbreviated).day()
            : .dateTime.month(.abbreviated).day().year()
        return "\(first.formatted(style)) – \(last.formatted(style))"
    }

    private func hero(_ window: AgendaUsageSummary.Window) -> some View {
        let billing = window.billing
        let responses = window.totals.events.formatted()
        let sources = AgendaUsageFormat.knownSources
            + window.bySource.keys.sorted().filter { !AgendaUsageFormat.knownSources.contains($0) }
        var notes: [String] = []
        if billing.configured {
            notes.append(billing.bySource.keys.sorted().map { src in
                let b = billing.bySource[src]!
                return b.unallocatedMicros > 0
                    ? "\(AgendaUsageFormat.source(src)) \(AgendaUsageFormat.usd(b.billedMicros)) — not split by project yet"
                    : "\(AgendaUsageFormat.source(src)) \(AgendaUsageFormat.usd(b.billedMicros)) split by its usage"
            }.joined(separator: " · "))
        }
        notes.append("By tool: " + sources.map { src in
            "\(AgendaUsageFormat.source(src)) \(window.bySource[src].map { AgendaUsageFormat.share($0.shareBp) } ?? "0%")"
        }.joined(separator: " · "))
        let unpriced = window.totals.unpricedEvents
        let unpricedNote = unpriced > 0
            ? "\(unpriced.formatted()) responses use a model without a known price and are not included." : ""
        if !billing.configured {
            notes.append("Estimated at pay-as-you-go API list prices — not what a subscription bills you."
                + (unpricedNote.isEmpty ? "" : " \(unpricedNote)"))
        } else if !unpricedNote.isEmpty {
            notes.append(unpricedNote)
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(AgendaUsageFormat.usd(billing.configured ? billing.billedMicros : window.totals.estimateMicros))
                .font(.system(size: 34, weight: .semibold, design: .serif).monospacedDigit())
                .foregroundStyle(AgendaPalette.text)
                .accessibilityIdentifier("usage-total")
            Text((billing.configured ? "actually paid " : "") + "\(rangeText(window)) · \(responses) model responses")
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
            ForEach(notes, id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(AgendaPalette.faint)
            }
        }
    }

    @ViewBuilder
    private func table(_ window: AgendaUsageSummary.Window, colors: AgendaUsageColors) -> some View {
        let total = window.totals.estimateMicros
        if window.projects.isEmpty {
            Text("No usage recorded in this range.")
                .font(.subheadline)
                .foregroundStyle(AgendaPalette.muted)
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("Project")
                    Spacer()
                    Text("Share").frame(width: 48, alignment: .trailing)
                    Text(window.billing.configured ? "Actual cost" : "API estimate")
                        .frame(width: 92, alignment: .trailing)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AgendaPalette.faint)
                .padding(.bottom, 6)
                ForEach(window.projects) { row in
                    Divider().overlay(AgendaPalette.softBorder)
                    HStack(spacing: 8) {
                        swatch(row.projectID, colors: colors)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.projectID == nil ? "Unattributed" : (row.name ?? "Project"))
                                .font(.subheadline)
                                .foregroundStyle(AgendaPalette.text)
                                .lineLimit(1)
                            Text("\(row.outputTokens.formatted()) output tokens")
                                .font(.caption2)
                                .foregroundStyle(AgendaPalette.faint)
                        }
                        Spacer(minLength: 4)
                        Text(AgendaUsageFormat.share(row.shareBp))
                            .frame(width: 48, alignment: .trailing)
                        Text(AgendaUsageFormat.usd(window.billing.configured ? row.allocatedMicros : row.estimateMicros))
                            .frame(width: 92, alignment: .trailing)
                    }
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(AgendaPalette.muted)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("usage-row-\(row.id)")
                }
            }
            let pct = { (key: String) -> String in
                guard total > 0, let m = window.byMethod[key] else { return "0%" }
                return "\(Int((100 * Double(m.estimateMicros) / Double(total)).rounded()))%"
            }
            Text("Attributed by agent todo markers \(pct("todo")) · working folder \(pct("cwd")) · manual \(pct("manual")) · unattributed \(pct("unattributed"))")
                .font(.caption)
                .foregroundStyle(AgendaPalette.faint)
        }
    }

    @ViewBuilder
    private func swatch(_ projectID: Int?, colors: AgendaUsageColors) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(projectID.map { colors.color(for: $0) } ?? AgendaUsageColors.unattributed(dark: colorScheme == .dark))
            .frame(width: 12, height: 12)
    }

    private func footer(_ summary: AgendaUsageSummary) -> some View {
        let generated = (try? Date(summary.generatedAt, strategy: .iso8601))
            .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? summary.generatedAt
        return Text("From the Mac, \(generated). Assign sessions and enter subscriptions on the Mac.")
            .font(.caption)
            .foregroundStyle(AgendaPalette.faint)
    }
}

enum AgendaUsageDay {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func date(_ key: String) -> Date? { formatter.date(from: key) }
    static func key(_ date: Date) -> String { formatter.string(from: date) }

    /// The `count` day keys ending on `last` (oldest first).
    static func keys(endingOn last: String, count: Int) -> [String] {
        guard let end = date(last) else { return [] }
        return (0..<count).reversed().compactMap {
            Calendar(identifier: .gregorian).date(byAdding: .day, value: -$0, to: end).map(key)
        }
    }
}

/// The chart's colors, as on the Mac: the window's top ten projects in
/// their own hues (close hues get different lightness), the rest grey.
struct AgendaUsageColors {
    static let top = 10
    var ranked: [Int] = []
    var colors: [Int: Color] = [:]
    let dark: Bool

    init(summary: AgendaUsageSummary, days: Int, dark: Bool) {
        self.dark = dark
        let keys = Set(AgendaUsageDay.keys(endingOn: summary.today, count: days))
        var sums: [(Int, Int64)] = []
        for project in summary.history ?? [] {
            guard let id = project.projectID else { continue }
            let total = project.byDay.reduce(Int64(0)) { keys.contains($1.key) ? $0 + $1.value : $0 }
            if total > 0 { sums.append((id, total)) }
        }
        sums.sort { $0.1 > $1.1 }
        ranked = sums.map(\.0)
        var placed: [(Double, Double)] = []
        for id in ranked.prefix(Self.top) {
            let hue = Self.hue(summary.colors?[String(id)])
            let near = placed.filter { min(abs($0.0 - hue), 360 - abs($0.0 - hue)) < 24 }.map(\.1)
            let shift = [0.0, 14, -14].first { !near.contains($0) } ?? 0
            placed.append((hue, shift))
            colors[id] = Self.hsl(hue: hue, shift: shift, dark: dark)
        }
    }

    func color(for id: Int) -> Color { colors[id] ?? Self.other(dark: dark) }

    static func other(dark: Bool) -> Color {
        dark ? Color(red: 0x5F / 255, green: 0x5C / 255, blue: 0x55 / 255)
            : Color(red: 0xB5 / 255, green: 0xB2 / 255, blue: 0xA8 / 255)
    }

    static func unattributed(dark: Bool) -> Color {
        dark ? Color(red: 0x85 / 255, green: 0x82 / 255, blue: 0x7A / 255)
            : Color(red: 0x8F / 255, green: 0x8C / 255, blue: 0x84 / 255)
    }

    static func hue(_ hex: String?) -> Double {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let n = Int(hex.dropFirst(), radix: 16) else { return 0 }
        let r = Double(n >> 16 & 255) / 255, g = Double(n >> 8 & 255) / 255, b = Double(n & 255) / 255
        let mx = max(r, g, b), d = mx - min(r, g, b)
        guard d > 0 else { return 0 }
        var h: Double
        if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) }
        else if mx == g { h = (b - r) / d + 2 }
        else { h = (r - g) / d + 4 }
        return ((h * 60 + 360).truncatingRemainder(dividingBy: 360)).rounded()
    }

    /// hsl(hue, 62%, 46% or 56% in dark mode, plus shift).
    static func hsl(hue: Double, shift: Double, dark: Bool) -> Color {
        let s = 0.62, l = ((dark ? 56 : 46) + shift) / 100
        let c = (1 - abs(2 * l - 1)) * s
        let hp = hue / 60
        let x = c * (1 - abs(hp.truncatingRemainder(dividingBy: 2) - 1))
        let (r1, g1, b1): (Double, Double, Double) = switch hp {
        case ..<1: (c, x, 0)
        case ..<2: (x, c, 0)
        case ..<3: (0, c, x)
        case ..<4: (0, x, c)
        case ..<5: (x, 0, c)
        default: (c, 0, x)
        }
        let m = l - c / 2
        return Color(.sRGB, red: r1 + m, green: g1 + m, blue: b1 + m)
    }
}

/// Spend per day over the window, stacked by project.
struct AgendaUsageChart: View {
    let summary: AgendaUsageSummary
    let days: Int
    let dark: Bool

    private struct Bar: Identifiable {
        var id: String { "\(day)-\(series)" }
        let day: Date
        let series: String
        let usd: Double
        let color: Color
        let order: Int
    }

    var body: some View {
        let colors = AgendaUsageColors(summary: summary, days: days, dark: dark)
        let keys = AgendaUsageDay.keys(endingOn: summary.today, count: days)
        let keySet = Set(keys)
        let top = Set(colors.ranked.prefix(AgendaUsageColors.top))
        var bars: [Bar] = []
        var legend: [(String, Color)] = []
        var others = false, unattributed = false
        for project in summary.history ?? [] {
            let name: String
            let color: Color
            let order: Int
            if let id = project.projectID, top.contains(id) {
                name = project.name ?? "Project"
                color = colors.color(for: id)
                order = colors.ranked.firstIndex(of: id) ?? 0
            } else if project.projectID != nil {
                name = "Other projects"; color = AgendaUsageColors.other(dark: dark); order = 100
            } else {
                name = "Unattributed"; color = AgendaUsageColors.unattributed(dark: dark); order = 101
            }
            var any = false
            for (key, micros) in project.byDay where keySet.contains(key) && micros > 0 {
                guard let day = AgendaUsageDay.date(key) else { continue }
                bars.append(Bar(day: day, series: name, usd: Double(micros) / 1e6, color: color, order: order))
                any = true
            }
            guard any else { continue }
            if order == 100 { others = true } else if order == 101 { unattributed = true }
            else if !legend.contains(where: { $0.0 == name }) { legend.append((name, color)) }
        }
        legend.sort { a, b in
            (colors.ranked.firstIndex { colors.colors[$0] == a.1 } ?? 0)
                < (colors.ranked.firstIndex { colors.colors[$0] == b.1 } ?? 0)
        }
        if others { legend.append(("Other projects", AgendaUsageColors.other(dark: dark))) }
        if unattributed { legend.append(("Unattributed", AgendaUsageColors.unattributed(dark: dark))) }
        let first = keys.first.flatMap(AgendaUsageDay.date) ?? Date()
        let last = keys.last.flatMap(AgendaUsageDay.date) ?? Date()

        return VStack(alignment: .leading, spacing: 10) {
            Chart(bars.sorted { $0.order < $1.order }) { bar in
                BarMark(
                    x: .value("Day", bar.day, unit: .day),
                    y: .value("Spend", bar.usd)
                )
                .foregroundStyle(bar.color)
            }
            .chartXScale(domain: first...last.addingTimeInterval(86400))
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(AgendaPalette.softBorder)
                    AxisValueLabel {
                        if let usd = value.as(Double.self) { Text(usd.formatted(.currency(code: "USD").precision(.fractionLength(0)))) }
                    }
                }
            }
            .frame(height: 180)
            .accessibilityIdentifier("usage-chart")
            AgendaFlowLegend(items: legend)
        }
    }
}

private struct AgendaFlowLegend: View {
    let items: [(String, Color)]

    var body: some View {
        MeetingFlowLayout(spacing: 6) {
            ForEach(items, id: \.0) { name, color in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                    Text(name).font(.caption).foregroundStyle(AgendaPalette.muted)
                }
                .padding(.trailing, 6)
            }
        }
    }
}

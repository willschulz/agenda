import AgendaSyncCore
import SwiftUI

// The Mac header's progress dots, on the phone: one dot per day, today first
// (with a ring that fills toward the daily goal), older days to the right.
// A dot's green deepens with the points finished that day; weekends and
// holidays are smaller. Tap a dot for that day's accomplishments; double-tap
// to switch it between workday and holiday, which the Mac picks up.

/// One finished todo, as the Mac's accomplishment popover lists it.
struct AgendaDayAccomplishment: Identifiable, Hashable {
    let id: String
    let text: String
    let projectID: String
    let projectName: String
    let effort: Double
    /// Sub-tasks at every level below it (big finishes get a star).
    let subtaskCount: Int
}

/// Points finished per local calendar day, worked out from the synced todos
/// the same way the Mac's /api/stats does.
struct AgendaProgressHistory: Equatable {
    /// The Mac counts an unpointed task as a quarter point (points on).
    static let unpointedEffort = 0.25

    private(set) var effortByDay: [String: Double] = [:]
    private(set) var itemsByDay: [String: [AgendaDayAccomplishment]] = [:]

    init(
        todos: [TodoViewValue],
        projects: [ProjectViewValue],
        pointsEnabled: Bool,
        calendar: Calendar = .current
    ) {
        let names = Dictionary(
            projects.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        var children: [String: [String]] = [:]
        for todo in todos {
            if let parent = todo.parentID { children[parent, default: []].append(todo.id) }
        }
        func subtasks(of id: String) -> Int {
            var total = 0
            var stack = children[id] ?? []
            var seen = Set<String>()
            while let next = stack.popLast() {
                guard seen.insert(next).inserted else { continue }
                total += 1
                stack.append(contentsOf: children[next] ?? [])
            }
            return total
        }
        var dated: [(Date, AgendaDayAccomplishment)] = []
        for todo in todos where todo.completed {
            guard
                let raw = todo.completedAt,
                let date = AgendaBoardPresentation.parseTimestamp(raw)
            else { continue }
            let effort = pointsEnabled
                ? todo.effort.map(Double.init) ?? Self.unpointedEffort
                : 1
            let item = AgendaDayAccomplishment(
                id: todo.id,
                text: todo.text,
                projectID: todo.projectID,
                projectName: names[todo.projectID] ?? "",
                effort: effort,
                subtaskCount: subtasks(of: todo.id)
            )
            dated.append((date, item))
            effortByDay[Self.key(date, calendar: calendar), default: 0] += effort
        }
        for (date, item) in dated.sorted(by: { $0.0 > $1.0 }) {
            itemsByDay[Self.key(date, calendar: calendar), default: []].append(item)
        }
    }

    static func key(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// 0 (no parent, or one sub-task), then 1-3 pips by size, as on the Mac.
    static func finishTier(_ subtasks: Int) -> Int {
        subtasks >= 8 ? 3 : subtasks >= 4 ? 2 : subtasks >= 2 ? 1 : 0
    }

    static func points(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }
}

/// A day on the strip.
struct AgendaProgressDay: Identifiable, Hashable {
    let id: String          // "YYYY-MM-DD"
    let date: Date
    let isToday: Bool
    let isNaturalWeekend: Bool
    let overridden: Bool
    let effort: Double
    let finishTier: Int
    let completedCount: Int

    /// Weekends and holidays (a weekday marked off, or a weekend day not
    /// marked as a workday).
    var isDayOff: Bool { isNaturalWeekend != overridden }
}

struct AgendaProgressDots: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    let history: AgendaProgressHistory

    @State private var selectedDay: String?

    private let dot: CGFloat = 8
    private let step: CGFloat = 15
    private let ring: CGFloat = 16

    var body: some View {
        GeometryReader { proxy in
            let count = max(1, Int((proxy.size.width - ring) / step) + 1)
            HStack(spacing: 0) {
                ForEach(days(count: count)) { day in
                    dotView(day)
                        .frame(width: day.isToday ? ring + 6 : step, height: proxy.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { toggle(day) }
                        .onTapGesture {
                            selectedDay = day.id
                            Tutorial.emit("dayOpened", day.isToday ? "today" : day.id)
                        }
                        .popover(
                            isPresented: Binding(
                                get: { selectedDay == day.id },
                                set: { if !$0, selectedDay == day.id { selectedDay = nil } }
                            ),
                            arrowEdge: .top
                        ) {
                            AgendaDayDetail(
                                day: day,
                                items: history.itemsByDay[day.id] ?? [],
                                pointsEnabled: sync.store.pointsEnabled,
                                goal: sync.store.dailyGoal,
                                isPending: sync.store.pendingDayOverrides[day.id] != nil,
                                toggle: { toggle(day) }
                            )
                            .presentationCompactAdaptation(.popover)
                            .tutorialAnchor(TutorialAnchorID.dayDetail)
                            .onDisappear { Tutorial.emit("dayClosed", day.isToday ? "today" : day.id) }
                        }
                        .accessibilityElement()
                        .accessibilityLabel(label(day))
                        .accessibilityHint("Shows what you finished that day")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { selectedDay = day.id }
                        .accessibilityAction(named: day.isDayOff ? "Mark as workday" : "Mark as holiday") {
                            toggle(day)
                        }
                        .accessibilityIdentifier("progress-dot-\(day.id)")
                        .tutorialAnchor(day.isToday ? TutorialAnchorID.todayDot : nil)
                }
                Spacer(minLength: 0)
            }
            .mask(
                LinearGradient(
                    stops: [.init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
        }
        .frame(height: 44)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Progress by day")
        .accessibilityIdentifier("progress-dots")
    }

    private func days(count: Int) -> [AgendaProgressDay] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let overrides = sync.store.dayOverrides
        let pending = sync.store.pendingDayOverrides
        return (0..<count).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else {
                return nil
            }
            let key = AgendaProgressHistory.key(date, calendar: calendar)
            let items = history.itemsByDay[key] ?? []
            let finished = items.reduce(0) {
                $0 + (AgendaProgressHistory.finishTier($1.subtaskCount) > 0 ? $1.subtaskCount : 0)
            }
            return AgendaProgressDay(
                id: key,
                date: date,
                isToday: offset == 0,
                isNaturalWeekend: calendar.isDateInWeekend(date),
                overridden: pending[key] ?? overrides.contains(key),
                effort: history.effortByDay[key] ?? 0,
                finishTier: AgendaProgressHistory.finishTier(finished),
                completedCount: items.count
            )
        }
    }

    @ViewBuilder private func dotView(_ day: AgendaProgressDay) -> some View {
        let goal = Double(max(1, sync.store.dailyGoal))
        let intensity = min(1, day.effort / goal)
        let goalMet = day.effort >= goal
        ZStack {
            if day.isToday && !day.isDayOff {
                Circle()
                    .stroke(AgendaPalette.border, lineWidth: 2)
                    .frame(width: ring, height: ring)
                Circle()
                    .trim(from: 0, to: intensity)
                    .stroke(AgendaPalette.green, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: ring, height: ring)
            }
            ZStack {
                Circle().fill(AgendaPalette.border)
                Circle().fill(AgendaPalette.green).opacity(intensity)
                if goalMet {
                    Circle()
                        .fill(AgendaPalette.green)
                        .brightness(-0.25)
                        .frame(width: dot * 3 / 7, height: dot * 3 / 7)
                }
            }
            .frame(width: dot, height: dot)
            .scaleEffect(day.isDayOff ? 4 / 7 : 1)
            if day.finishTier > 0 {
                HStack(spacing: 1.5) {
                    ForEach(0..<day.finishTier, id: \.self) { _ in
                        Circle().fill(AgendaPalette.accent).frame(width: 2.5, height: 2.5)
                    }
                }
                .offset(y: -(day.isToday ? ring : dot) / 2 - 4)
            }
        }
        .opacity(sync.store.pendingDayOverrides[day.id] != nil ? 0.6 : 1)
    }

    private func label(_ day: AgendaProgressDay) -> String {
        var parts = [day.date.formatted(.dateTime.weekday(.wide).month().day())]
        if day.isToday { parts.append("today") }
        parts.append(day.completedCount == 1 ? "1 completed" : "\(day.completedCount) completed")
        if sync.store.pointsEnabled {
            parts.append("\(AgendaProgressHistory.points(day.effort)) points")
        }
        parts.append(day.isDayOff ? "day off" : "workday")
        return parts.joined(separator: ", ")
    }

    private func toggle(_ day: AgendaProgressDay) {
        guard sync.store.pendingDayOverrides[day.id] == nil else {
            board.showToast("Waiting for your Mac to confirm the last change to this day")
            return
        }
        AgendaHaptics.tap()
        sync.setDayOverride(date: day.id, overridden: !day.overridden)
        let name = day.isToday ? "Today" : day.date.formatted(.dateTime.weekday(.abbreviated).month().day())
        board.showToast(day.isDayOff ? "\(name) is a workday" : "\(name) is a day off")
    }
}

/// What a dot shows when tapped: the Mac's accomplishment popover.
struct AgendaDayDetail: View {
    let day: AgendaProgressDay
    let items: [AgendaDayAccomplishment]
    let pointsEnabled: Bool
    let goal: Int
    let isPending: Bool
    let toggle: () -> Void

    @State private var openProject: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header
                if !finishes.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(finishes) { item in
                            (Text("★ ").foregroundStyle(AgendaPalette.accent)
                                + Text("Finished “\(item.text)” ")
                                + Text("· \(item.subtaskCount) sub-tasks")
                                .foregroundStyle(AgendaPalette.muted))
                                .font(.footnote)
                        }
                    }
                    .padding(.bottom, 6)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
                    }
                }
                if items.isEmpty {
                    Text(day.isToday ? "Nothing finished yet today." : "Nothing finished this day.")
                        .font(.subheadline)
                        .foregroundStyle(AgendaPalette.muted)
                } else {
                    ForEach(groups, id: \.id) { group in
                        projectGroup(group)
                    }
                }
                dayType
            }
            .padding(14)
        }
        .frame(width: 320)
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background(AgendaPalette.elevated)
        .accessibilityIdentifier("day-detail")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(day.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().year()))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AgendaPalette.text)
            Text(summary)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(AgendaPalette.muted)
        }
    }

    private var summary: String {
        var text = items.count == 1 ? "1 completed" : "\(items.count) completed"
        let total = items.reduce(0) { $0 + $1.effort }
        if pointsEnabled {
            text += " · \(AgendaProgressHistory.points(total)) pts"
            if day.isToday { text += " of \(goal)" }
        }
        return text
    }

    private var finishes: [AgendaDayAccomplishment] {
        items.filter { AgendaProgressHistory.finishTier($0.subtaskCount) > 0 }
            .sorted { $0.subtaskCount > $1.subtaskCount }
    }

    private struct Group {
        let id: String
        let name: String
        var items: [AgendaDayAccomplishment]
        var effort: Double
    }

    private var groups: [Group] {
        var order: [String] = []
        var byID: [String: Group] = [:]
        for item in items {
            if byID[item.projectID] == nil {
                order.append(item.projectID)
                byID[item.projectID] = Group(id: item.projectID, name: item.projectName, items: [], effort: 0)
            }
            byID[item.projectID]?.items.append(item)
            byID[item.projectID]?.effort += item.effort
        }
        return order.compactMap { byID[$0] }
    }

    private func projectGroup(_ group: Group) -> some View {
        let open = openProject == group.id
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { openProject = open ? nil : group.id }
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(AgendaPalette.faint)
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AgendaPalette.text)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(groupMeta(group))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AgendaPalette.muted)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("day-project-\(group.name)")
            if open {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(group.items) { item in
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.text)
                                .font(.footnote)
                                .foregroundStyle(AgendaPalette.text)
                            Spacer(minLength: 8)
                            if pointsEnabled {
                                Text("\(AgendaProgressHistory.points(item.effort)) pt\(item.effort == 1 ? "" : "s")")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(AgendaPalette.faint)
                            }
                        }
                    }
                }
                .padding(.leading, 18)
            }
        }
    }

    private func groupMeta(_ group: Group) -> String {
        var text = group.items.count == 1 ? "1 task" : "\(group.items.count) tasks"
        if pointsEnabled { text += " · \(AgendaProgressHistory.points(group.effort)) pts" }
        return text
    }

    private var dayType: some View {
        HStack {
            Label(
                day.isDayOff ? "Day off" : "Workday",
                systemImage: day.isDayOff ? "sun.max" : "briefcase"
            )
            .font(.footnote)
            .foregroundStyle(AgendaPalette.muted)
            Spacer(minLength: 8)
            Button(day.isDayOff ? "Make Workday" : "Make Day Off", action: toggle)
                .font(.footnote.weight(.semibold))
                .tint(AgendaPalette.accent)
                .disabled(isPending)
                .accessibilityIdentifier("day-toggle")
        }
        .padding(.top, 6)
        .overlay(alignment: .top) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
    }
}

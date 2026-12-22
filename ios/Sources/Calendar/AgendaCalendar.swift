import SwiftUI

// Calendar (an iPhone Labs switch, docs/features/calendar.md): the Mac's
// calendar on the phone. This week's days take the place of the progress
// dots; a tap opens the month, the day's circle and the day's list. Each
// todo has one date button whose menu plans it for a day or sets its
// deadline. A todo's day is its synced `scheduled_date`; it's separate from
// the deadline, so a planned day never makes a todo overdue.

/// The switch: this iPhone's own (UserDefaults), off by default. The Mac's
/// Calendar switch is its own and doesn't reach the phone.
enum AgendaCalendarLab {
    static let key = "agenda.labs.calendar"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

private struct AgendaCalendarOnKey: EnvironmentKey {
    static let defaultValue = false
}

private struct AgendaPlanningEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The Calendar lab is on on this iPhone.
    var agendaCalendarOn: Bool {
        get { self[AgendaCalendarOnKey.self] }
        set { self[AgendaCalendarOnKey.self] = newValue }
    }

    /// Todos can be planned for a day: the lab is on and the Mac takes
    /// planned days (MobileAgendaStore.scheduledDatesSupported).
    var agendaPlanningEnabled: Bool {
        get { self[AgendaPlanningEnabledKey.self] }
        set { self[AgendaPlanningEnabledKey.self] = newValue }
    }
}

/// "YYYY-MM-DD" days, in the phone's own calendar, and their labels as the
/// Mac board words them.
enum AgendaDay {
    static func key(_ date: Date, calendar: Calendar = .current) -> String {
        AgendaProgressHistory.key(date, calendar: calendar)
    }

    static func date(_ key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static func adding(_ days: Int, to key: String, calendar: Calendar = .current) -> String {
        guard let date = date(key, calendar: calendar),
              let moved = calendar.date(byAdding: .day, value: days, to: date)
        else { return key }
        return self.key(moved, calendar: calendar)
    }

    static func today(_ now: Date = Date()) -> String { key(now) }

    /// "Today", "Tmrw", "Yest.", "Thu" (this coming week), "Oct 21": short
    /// enough for a todo row.
    static func short(_ key: String, now: Date = Date()) -> String {
        let today = today(now)
        if key == today { return "Today" }
        if key == adding(1, to: today) { return "Tmrw" }
        if key == adding(-1, to: today) { return "Yest." }
        guard let date = date(key) else { return key }
        if key > today, key <= adding(6, to: today) {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "Today", "Tomorrow", "Yesterday", "Thu, Oct 16".
    static func long(_ key: String, now: Date = Date()) -> String {
        let today = today(now)
        if key == today { return "Today" }
        if key == adding(1, to: today) { return "Tomorrow" }
        if key == adding(-1, to: today) { return "Yesterday" }
        guard let date = date(key) else { return key }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "Today", "In 3 days", "2 days ago".
    static func relative(_ key: String, now: Date = Date()) -> String {
        guard let day = date(key) else { return key }
        let start = Calendar.current.startOfDay(for: now)
        let days = Calendar.current.dateComponents([.day], from: start, to: day).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return days > 0 ? "In \(days) days" : "\(-days) days ago"
        }
    }

    /// The Sunday on or before the 1st of `month`'s month: the first cell
    /// of the six-week grid, as on the Mac.
    static func gridStart(month: Date, calendar: Calendar = .current) -> Date {
        let first = calendar.date(from: calendar.dateComponents([.year, .month], from: month)) ?? month
        let weekday = calendar.component(.weekday, from: first)  // 1 = Sunday
        return calendar.date(byAdding: .day, value: 1 - weekday, to: first) ?? first
    }

    /// The Sunday on or before `date`.
    static func weekStart(_ date: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: day)
        return calendar.date(byAdding: .day, value: 1 - weekday, to: day) ?? day
    }
}

/// What the calendar shows for each day: what was finished (from the synced
/// todos, as the dots count it) and what is planned.
struct AgendaCalendarModel {
    let history: AgendaProgressHistory
    /// Todos planned for each day, open ones first (in progress on top).
    let plannedByDay: [String: [TodoViewValue]]
    let projectNames: [String: String]
    let pointsEnabled: Bool
    let goal: Double
    let dayOverrides: Set<String>
    let pendingDayOverrides: [String: Bool]

    init(
        todos: [TodoViewValue],
        projects: [ProjectViewValue],
        history: AgendaProgressHistory,
        pointsEnabled: Bool,
        dailyGoal: Int,
        dayOverrides: Set<String>,
        pendingDayOverrides: [String: Bool]
    ) {
        self.history = history
        self.pointsEnabled = pointsEnabled
        goal = Double(max(1, dailyGoal))
        self.dayOverrides = dayOverrides
        self.pendingDayOverrides = pendingDayOverrides
        projectNames = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var byDay: [String: [TodoViewValue]] = [:]
        for todo in todos {
            if let day = todo.scheduledDate { byDay[day, default: []].append(todo) }
        }
        func rank(_ todo: TodoViewValue) -> Int { todo.completed ? 2 : todo.inProgress ? 0 : 1 }
        plannedByDay = byDay.mapValues { list in
            list.enumerated()
                .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                .map(\.element)
        }
    }

    func done(_ day: String) -> Double { history.effortByDay[day] ?? 0 }

    func planned(_ day: String) -> [TodoViewValue] { plannedByDay[day] ?? [] }

    /// Points (or todos, with points off) still planned and open that day.
    func plannedOpenPoints(_ day: String) -> Double {
        planned(day).filter { !$0.completed }.reduce(0) { $0 + points($1) }
    }

    func points(_ todo: TodoViewValue) -> Double {
        guard pointsEnabled else { return 1 }
        return todo.effort.map(Double.init) ?? AgendaProgressHistory.unpointedEffort
    }

    func isOverridden(_ day: String) -> Bool {
        pendingDayOverrides[day] ?? dayOverrides.contains(day)
    }

    /// Weekends and the days marked off (a weekday marked off, or a
    /// weekend day not marked as a workday).
    func isDayOff(_ day: String) -> Bool {
        guard let date = AgendaDay.date(day) else { return false }
        return Calendar.current.isDateInWeekend(date) != isOverridden(day)
    }

    /// Finished that day but not planned for it.
    func alsoFinished(_ day: String) -> [AgendaDayAccomplishment] {
        let plannedIDs = Set(planned(day).map(\.id))
        return (history.itemsByDay[day] ?? []).filter { !plannedIDs.contains($0.id) }
    }

    var unit: String { pointsEnabled ? "pts" : "tasks" }
}

/// One day as a calendar cell draws it: greener as work is finished,
/// bolder once the goal is met, a short bar for planned todos (red when a
/// passed day kept some undone, green once all are done), greyed on days off.
struct AgendaCalendarDayCell: View {
    let day: String
    let model: AgendaCalendarModel
    let today: String
    var selected = false
    var outside = false
    var size: CGFloat = 30

    var body: some View {
        let done = model.done(day)
        let intensity = min(1, done / model.goal)
        let planned = model.planned(day)
        let open = planned.filter { !$0.completed }.count
        let number = AgendaDay.date(day).map { Calendar.current.component(.day, from: $0) } ?? 0
        VStack(spacing: 2) {
            ZStack {
                Circle().fill(AgendaPalette.green.opacity(0.85 * intensity))
                if day == today {
                    Circle().strokeBorder(AgendaPalette.accent, lineWidth: 1.6)
                }
                if selected {
                    Circle().strokeBorder(AgendaPalette.text, lineWidth: 2)
                }
                Text("\(number)")
                    .font(.system(size: size * 0.43, weight: done >= model.goal || day == today ? .bold : .regular)
                        .monospacedDigit())
                    .foregroundStyle(intensity > 0.55 ? Color.white : AgendaPalette.text)
            }
            .frame(width: size, height: size)
            Capsule()
                .fill(planned.isEmpty ? Color.clear
                      : open == 0 ? AgendaPalette.green
                      : day < today ? AgendaPalette.blocker : AgendaPalette.muted)
                .frame(width: size * 0.45, height: 3)
        }
        .opacity(outside ? 0.35 : model.isDayOff(day) ? 0.55 : 1)
        .opacity(model.pendingDayOverrides[day] != nil ? 0.6 : 1)
        .accessibilityElement()
        .accessibilityLabel(label(done: done, planned: planned.count, open: open))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func label(done: Double, planned: Int, open: Int) -> String {
        var parts = [AgendaDay.long(day)]
        if done > 0 { parts.append("\(AgendaProgressHistory.points(done)) \(model.unit) done") }
        if open > 0 {
            parts.append(open == 1 ? "1 todo planned" : "\(open) todos planned")
        } else if planned > 0 {
            parts.append("everything planned is done")
        }
        if model.isDayOff(day) { parts.append("day off") }
        return parts.joined(separator: ", ")
    }
}

/// The header's calendar: this week, Sunday first, in place of the dots.
/// A tap on a day opens the calendar on it.
struct AgendaCalendarWeek: View {
    @EnvironmentObject private var board: AgendaBoardController
    let model: AgendaCalendarModel

    var body: some View {
        let today = AgendaDay.today()
        let start = AgendaDay.weekStart(Date())
        let days = (0..<7).map { AgendaDay.key(Calendar.current.date(byAdding: .day, value: $0, to: start) ?? start) }
        HStack(spacing: 0) {
            ForEach(days, id: \.self) { day in
                Button {
                    board.calendarRoute = AgendaCalendarRoute(day: day)
                    Tutorial.emit("calendarOpened", day == today ? "today" : day)
                } label: {
                    VStack(spacing: 1) {
                        Text(AgendaDay.date(day).map { $0.formatted(.dateTime.weekday(.narrow)) } ?? "")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AgendaPalette.faint)
                        AgendaCalendarDayCell(day: day, model: model, today: today, size: 26)
                            // Learn Agenda's first calendar step rings today.
                            .tutorialAnchor(day == today ? TutorialAnchorID.calendarToday : nil)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("calendar-day-\(day)")
            }
        }
        .frame(height: 44)
        .tutorialAnchor(TutorialAnchorID.calendarWeek)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("This week")
        .accessibilityIdentifier("calendar-week")
    }
}

struct AgendaCalendarRoute: Identifiable, Equatable {
    let day: String
    var id: String { day }
}

/// The calendar: the month, the selected day's circle, and its list.
struct AgendaCalendarSheet: View {
    @EnvironmentObject private var sync: MobileSyncController
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String
    @State private var month: Date

    init(day: String) {
        _selected = State(initialValue: day)
        _month = State(initialValue: AgendaDay.date(day) ?? Date())
    }

    private var model: AgendaCalendarModel {
        let store = sync.store
        return AgendaCalendarModel(
            todos: store.todos,
            projects: store.projects,
            history: AgendaProgressHistory(
                todos: store.todos, projects: store.projects, pointsEnabled: store.pointsEnabled
            ),
            pointsEnabled: store.pointsEnabled,
            dailyGoal: store.dailyGoal,
            dayOverrides: store.dayOverrides,
            pendingDayOverrides: store.pendingDayOverrides
        )
    }

    var body: some View {
        let model = self.model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    monthGrid(model)
                        .tutorialAnchor(TutorialAnchorID.calendarMonth)
                    VStack(alignment: .leading, spacing: 18) {
                        AgendaCalendarRing(day: selected, model: model)
                        AgendaCalendarDayList(day: selected, model: model)
                    }
                    .tutorialAnchor(TutorialAnchorID.calendarDay)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(AgendaPalette.background)
            .navigationTitle("Calendar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("calendar-done")
                        .tutorialAnchor(TutorialAnchorID.calendarDone)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar-sheet")
        .onDisappear { Tutorial.emit("calendarClosed") }
    }

    private func monthGrid(_ model: AgendaCalendarModel) -> some View {
        let calendar = Calendar.current
        let today = AgendaDay.today()
        let start = AgendaDay.gridStart(month: month)
        let shownMonth = calendar.component(.month, from: month)
        let cells = (0..<42).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
        return VStack(spacing: 8) {
            HStack {
                Text(month.formatted(.dateTime.month(.wide).year()))
                    .font(.headline)
                    .foregroundStyle(AgendaPalette.text)
                Spacer()
                Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous month")
                Button("Today") { select(today) }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("calendar-today")
                Button { shift(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next month")
            }
            .tint(AgendaPalette.accent)
            HStack(spacing: 0) {
                ForEach(Array(["S", "M", "T", "W", "T", "F", "S"].enumerated()), id: \.offset) { _, letter in
                    Text(letter)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AgendaPalette.faint)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 6) {
                ForEach(cells, id: \.self) { date in
                    let day = AgendaDay.key(date)
                    Button { select(day) } label: {
                        AgendaCalendarDayCell(
                            day: day, model: model, today: today,
                            selected: day == selected,
                            outside: calendar.component(.month, from: date) != shownMonth,
                            size: 34
                        )
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("calendar-cell-\(day)")
                }
            }
        }
        .padding(12)
        .background(AgendaPalette.elevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AgendaPalette.softBorder))
    }

    private func select(_ day: String) {
        AgendaHaptics.tick()
        selected = day
        if let date = AgendaDay.date(day) { month = date }
    }

    private func shift(_ months: Int) {
        month = Calendar.current.date(byAdding: .month, value: months, to: month) ?? month
    }
}

/// The day's circle: what was finished against the daily goal, and a paler
/// arc for what's still planned, so you can see whether the plan fits.
struct AgendaCalendarRing: View {
    let day: String
    let model: AgendaCalendarModel

    var body: some View {
        let done = model.done(day)
        let planned = model.plannedOpenPoints(day)
        let doneFraction = min(1, done / model.goal)
        let plannedFraction = min(1 - doneFraction, planned / model.goal)
        let goal = AgendaProgressHistory.points(model.goal)
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(AgendaPalette.border, lineWidth: 12)
                if plannedFraction > 0 {
                    Circle()
                        .trim(from: doneFraction, to: doneFraction + plannedFraction)
                        .stroke(AgendaPalette.green.opacity(0.3), style: StrokeStyle(lineWidth: 12))
                        .rotationEffect(.degrees(-90))
                }
                if doneFraction > 0 {
                    Circle()
                        .trim(from: 0, to: doneFraction)
                        .stroke(AgendaPalette.green, style: StrokeStyle(
                            lineWidth: 12, lineCap: doneFraction >= 1 ? .butt : .round
                        ))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 0) {
                    Text(AgendaProgressHistory.points(done))
                        .font(.system(size: 26, weight: .semibold).monospacedDigit())
                        .foregroundStyle(AgendaPalette.text)
                    Text("of \(goal) \(model.unit)")
                        .font(.caption)
                        .foregroundStyle(AgendaPalette.muted)
                    if done >= model.goal {
                        Text("Goal met")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AgendaPalette.green)
                    }
                }
            }
            .padding(6)
            .frame(width: 124, height: 124)
            VStack(alignment: .leading, spacing: 6) {
                Text(AgendaDay.long(day))
                    .font(.headline)
                    .foregroundStyle(AgendaPalette.text)
                legend(AgendaPalette.green, "\(AgendaProgressHistory.points(done)) done")
                if planned > 0 {
                    legend(AgendaPalette.green.opacity(0.3), "\(AgendaProgressHistory.points(planned)) planned")
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement()
        .accessibilityLabel(
            "\(AgendaDay.long(day)): \(AgendaProgressHistory.points(done)) of \(goal) \(model.unit) done, "
                + "\(AgendaProgressHistory.points(planned)) more planned"
        )
        .accessibilityIdentifier("calendar-ring")
    }

    private func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).font(.subheadline.monospacedDigit()).foregroundStyle(AgendaPalette.muted)
        }
    }
}

/// The day's list: the todos planned for it, each with a box to tick it off
/// and × to take it off the day, then the rest finished that day.
struct AgendaCalendarDayList: View {
    @EnvironmentObject private var sync: MobileSyncController
    let day: String
    let model: AgendaCalendarModel

    var body: some View {
        let today = AgendaDay.today()
        let dayOff = model.isDayOff(day)
        let planned = model.planned(day)
        let also = model.alsoFinished(day)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AgendaDay.date(day)?.formatted(.dateTime.weekday(.wide).month(.wide).day()) ?? day)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AgendaPalette.text)
                    Text(AgendaDay.relative(day) + (dayOff ? " · day off" : ""))
                        .font(.footnote)
                        .foregroundStyle(AgendaPalette.muted)
                }
                Spacer(minLength: 8)
                Button(dayOff ? "Mark as workday" : "Mark as day off") { toggleDayOff(dayOff) }
                    .font(.footnote.weight(.semibold))
                    .tint(AgendaPalette.accent)
                    .disabled(model.pendingDayOverrides[day] != nil)
                    .accessibilityIdentifier("calendar-day-off")
            }
            section("Planned for this day")
            if planned.isEmpty {
                Text("Nothing planned yet. Touch and hold a todo, then Date › Today, or tap its date.")
                    .font(.footnote)
                    .foregroundStyle(AgendaPalette.muted)
            } else {
                VStack(spacing: 0) {
                    ForEach(planned) { todo in
                        plannedRow(todo, overdue: !todo.completed && day < today)
                    }
                }
            }
            if !also.isEmpty {
                section("Also finished this day")
                VStack(spacing: 0) {
                    ForEach(also) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(AgendaPalette.green)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.text).font(.subheadline).foregroundStyle(AgendaPalette.text)
                                Text(item.projectName).font(.caption).foregroundStyle(AgendaPalette.muted)
                            }
                            Spacer(minLength: 8)
                            if model.pointsEnabled {
                                Text("\(AgendaProgressHistory.points(item.effort)) pts")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(AgendaPalette.faint)
                            }
                        }
                        .padding(.vertical, 7)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar-day-list")
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(AgendaPalette.faint)
            .padding(.top, 4)
    }

    private func plannedRow(_ todo: TodoViewValue, overdue: Bool) -> some View {
        let locked = sync.store.statusLockedTodoIDs.contains(todo.id)
        return HStack(alignment: .center, spacing: 10) {
            Button {
                if todo.completed { AgendaHaptics.tap() } else { AgendaHaptics.success() }
                sync.setCompleted(todoID: todo.id, completed: !todo.completed)
                if !todo.completed { Tutorial.emit("todoCompleted", todo.id) }
            } label: {
                Image(systemName: todo.completed ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(todo.completed ? AgendaPalette.green : AgendaPalette.muted)
                    .frame(width: 26, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(locked)
            .accessibilityLabel(todo.completed ? "Mark not done" : "Mark done")
            .accessibilityIdentifier("calendar-check-\(todo.id)")
            VStack(alignment: .leading, spacing: 1) {
                Text(todo.text)
                    .font(.subheadline)
                    .foregroundStyle(todo.completed ? AgendaPalette.muted : AgendaPalette.text)
                    .strikethrough(todo.completed, color: AgendaPalette.faint)
                (Text(model.projectNames[todo.projectID] ?? "")
                    + Text(todo.inProgress && !todo.completed ? " · in progress" : "")
                        .foregroundColor(AgendaPalette.inProgress)
                    + Text(overdue ? " · not done" : "")
                        .foregroundColor(AgendaPalette.blocker))
                    .font(.caption)
                    .foregroundStyle(AgendaPalette.muted)
            }
            Spacer(minLength: 8)
            if model.pointsEnabled {
                Text(todo.effort.map { "\($0) pts" } ?? "—")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AgendaPalette.faint)
            }
            Button {
                AgendaHaptics.tap()
                sync.updateTodo(todoID: todo.id, fields: ["scheduled_date": NSNull()], statusText: "Taking off the day…")
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AgendaPalette.faint)
                    .frame(width: 30, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Take off this day")
            .accessibilityIdentifier("calendar-remove-\(todo.id)")
        }
        .padding(.vertical, 3)
        .opacity(todo.completed ? 0.7 : 1)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
    }

    private func toggleDayOff(_ dayOff: Bool) {
        AgendaHaptics.tap()
        sync.setDayOverride(date: day, overridden: !model.isOverridden(day))
    }
}

// MARK: - The date button

/// What a todo's date button says: its planned day and its deadline in one
/// ("Thu", "Thu · due Fri", "Due Fri").
struct AgendaTodoDateLabel: View {
    @Environment(\.agendaBoardScale) private var scale
    let todo: TodoViewValue

    var body: some View {
        let today = AgendaDay.today()
        let overdue = todo.scheduledDate.map { $0 < today && !todo.completed } ?? false
        let due = todo.deadline.map { AgendaDeadline.describe($0) }
        HStack(spacing: scale.s(3)) {
            Image(systemName: "calendar")
            if let day = todo.scheduledDate {
                Text(AgendaDay.short(day))
                    .foregroundStyle(overdue ? AgendaPalette.blocker : AgendaPalette.accent)
            }
            if let deadline = todo.deadline {
                if todo.scheduledDate != nil { Text("·").foregroundStyle(AgendaPalette.faint) }
                Text((todo.scheduledDate != nil ? "due " : "Due ") + AgendaDay.short(deadline))
                    .foregroundStyle(due?.urgent == true && !todo.completed ? AgendaPalette.blocker : AgendaPalette.muted)
            }
        }
        .font(scale.font(11, weight: .medium))
        .foregroundStyle(AgendaPalette.muted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(todo))
    }

    static func spoken(_ todo: TodoViewValue) -> String {
        var parts: [String] = []
        if let day = todo.scheduledDate { parts.append("Planned for \(AgendaDay.long(day))") }
        if let deadline = todo.deadline { parts.append("Deadline: \(AgendaDeadline.describe(deadline).text)") }
        return parts.isEmpty ? "Plan for a day or set a deadline" : parts.joined(separator: "; ")
    }
}

/// The date button on a row with a planned day or a deadline (with the
/// calendar on, in place of the deadline clock). Its menu is the same one
/// the row's touch-and-hold menu has under Date.
struct AgendaTodoDateButton: View {
    @Environment(\.agendaBoardScale) private var scale
    let todo: TodoViewValue

    var body: some View {
        Menu {
            AgendaTodoDateMenu(todo: todo)
        } label: {
            AgendaTodoDateLabel(todo: todo)
                .padding(.vertical, scale.s(2))
                .padding(.trailing, scale.s(4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AgendaTodoDateLabel.spoken(todo))
        .accessibilityIdentifier("date-\(todo.id)")
        .tutorialAnchor(TutorialAnchorID.dateButton + todo.id)
    }
}

/// The date menu: "Plan for a day" (Today, Tomorrow, Pick a Day…, Take Off
/// the Day) and "Deadline", as the Mac's date button has.
struct AgendaTodoDateMenu: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaPlanningEnabled) private var planning
    let todo: TodoViewValue

    var body: some View {
        let today = AgendaDay.today()
        let tomorrow = AgendaDay.adding(1, to: today)
        Section("Plan for a day") {
            if planning {
                Button { plan(today) } label: {
                    Label("Today", systemImage: todo.scheduledDate == today ? "checkmark" : "sun.max")
                }
                Button { plan(tomorrow) } label: {
                    Label("Tomorrow", systemImage: todo.scheduledDate == tomorrow ? "checkmark" : "sunrise")
                }
                Button {
                    board.datePick = AgendaDatePickRequest(todoID: todo.id, kind: .day, current: todo.scheduledDate)
                } label: {
                    if let day = todo.scheduledDate, day != today, day != tomorrow {
                        Label("Pick a Day… (\(AgendaDay.short(day)))", systemImage: "checkmark")
                    } else {
                        Label("Pick a Day…", systemImage: "calendar")
                    }
                }
                if todo.scheduledDate != nil {
                    Button(role: .destructive) { plan(nil) } label: {
                        Label("Take Off the Day", systemImage: "calendar.badge.minus")
                    }
                }
            } else {
                Text("Needs a newer Agenda on your Mac")
            }
        }
        Section("Deadline") {
            Button {
                board.datePick = AgendaDatePickRequest(todoID: todo.id, kind: .deadline, current: todo.deadline)
            } label: {
                Label(
                    todo.deadline.map { "Deadline… (\(AgendaDay.short($0)))" } ?? "Set a Deadline…",
                    systemImage: "clock"
                )
            }
            if todo.deadline != nil {
                Button(role: .destructive) {
                    AgendaHaptics.tap()
                    sync.updateTodo(todoID: todo.id, fields: ["deadline": NSNull()])
                } label: {
                    Label("Clear Deadline", systemImage: "clock.badge.xmark")
                }
            }
        }
    }

    private func plan(_ day: String?) {
        AgendaTodoDates.plan(todo, day, sync: sync, board: board)
    }
}

enum AgendaTodoDates {
    @MainActor
    static func plan(
        _ todo: TodoViewValue,
        _ day: String?,
        sync: MobileSyncController,
        board: AgendaBoardController
    ) {
        guard todo.scheduledDate != day else { return }
        AgendaHaptics.tap()
        sync.updateTodo(
            todoID: todo.id,
            fields: ["scheduled_date": day.map { $0 as Any } ?? NSNull()],
            statusText: day == nil ? "Taking off the day…" : "Planning…"
        )
        board.showToast(day.map { "Planned for \(AgendaDay.long($0))" } ?? "Taken off its day")
        if day != nil { Tutorial.emit("dayPlanned", todo.id) }
    }
}

struct AgendaDatePickRequest: Identifiable, Equatable {
    enum Kind { case day, deadline }
    let todoID: String
    let kind: Kind
    let current: String?
    var id: String { todoID + (kind == .day ? "-day" : "-deadline") }
}

/// Picking another day, or the deadline, from the date menu.
struct AgendaDatePickSheet: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.dismiss) private var dismiss
    let request: AgendaDatePickRequest
    @State private var date: Date

    init(request: AgendaDatePickRequest) {
        self.request = request
        _date = State(initialValue: request.current.flatMap { AgendaDay.date($0) }
            ?? Calendar.current.startOfDay(for: Date()))
    }

    var body: some View {
        NavigationStack {
            DatePicker(
                request.kind == .day ? "Day" : "Deadline",
                selection: $date,
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .tint(AgendaPalette.accent)
            .padding(.horizontal, 12)
            .accessibilityIdentifier("date-pick")
            Spacer(minLength: 0)
            .navigationTitle(request.kind == .day ? "Plan for a Day" : "Deadline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.kind == .day ? "Plan" : "Set") {
                        commit()
                        dismiss()
                    }
                    .accessibilityIdentifier("date-pick-save")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func commit() {
        let day = AgendaDay.key(date)
        guard let todo = sync.store.todos.first(where: { $0.id == request.todoID }) else { return }
        switch request.kind {
        case .day:
            AgendaTodoDates.plan(todo, day, sync: sync, board: board)
        case .deadline:
            guard todo.deadline != day else { return }
            AgendaHaptics.tap()
            sync.updateTodo(todoID: todo.id, fields: ["deadline": day])
        }
    }
}

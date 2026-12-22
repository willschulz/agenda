import SwiftUI

/// The Mac's Settings pane on the phone. Board settings change on the Mac
/// (and show here at once); appearance and the usage dials are this phone's
/// own; the rest needs the Mac and shows its state.
struct AgendaSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sync: MobileSyncController
    @AppStorage("AgendaAppearance") private var appearance = "auto"
    @AppStorage("AgendaPaceDockHidden") private var dockHidden = false
    @AppStorage(AgendaCalendarLab.key) private var calendarOn = false

    /// Values being adjusted, sent once the stepping pauses so a run of
    /// taps makes one change on the Mac rather than many.
    @State private var drafts: [String: AgendaSettingValue] = [:]
    @State private var sends: [String: Task<Void, Never>] = [:]

    private var settings: AgendaEffectiveSettings { sync.store.settings }
    private var points: Bool { boolValue(AgendaBoardSettingName.pointsEnabled, settings.pointsEnabled) }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                boardSection
                phoneSection
                TutorialSettingsSection(close: { dismiss() })
                    .id("settings-learn")
                macSection
            }
            .onAppear {
                // Learn Agenda's step about this row: it sits below the fold.
                TutorialCenter.shared.register(action: "showLearn") {
                    withAnimation { proxy.scrollTo("settings-learn", anchor: .center) }
                }
            }
            }
            .scrollContentBackground(.hidden)
            .background(AgendaPalette.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings-done")
                        .tutorialAnchor(TutorialAnchorID.settingsDone)
                }
            }
            .onChange(of: settings) { _, now in
                // A draft that has arrived is no longer needed.
                drafts = drafts.filter { name, value in
                    AgendaEffectiveSettings.value(of: name, in: now) != value
                }
            }
        }
        .accessibilityIdentifier("settings-pane")
        .onAppear { Tutorial.emit("settingsOpened") }
        .onDisappear { Tutorial.emit("settingsClosed") }
    }

    // MARK: Board (on the Mac)

    private var boardSection: some View {
        Section {
            described(points
                ? "Bigger tasks weigh more (1, 2, 3, 5, 8, 13)."
                : "Every task counts as 1 and point badges are hidden. Points already set are kept.") {
                Toggle("Effort points", isOn: Binding(
                    get: { points },
                    set: { send(AgendaBoardSettingName.pointsEnabled, .bool($0), wait: false) }
                ))
                .accessibilityIdentifier("setting-points-enabled")
            }
            .tutorialAnchor(TutorialAnchorID.settingsBoard)
            described("Dots fill toward this; the ring around today shows how close you are.") {
                stepper(
                    points ? "Daily effort goal" : "Daily goal",
                    unit: points ? "pts" : "tasks",
                    name: AgendaBoardSettingName.dailyGoal,
                    current: settings.dailyGoal, range: 1...50,
                    id: "setting-daily-goal"
                )
            }
            .tutorialAnchor(TutorialAnchorID.settingsBoard)
            described(points
                ? "Effort points a day that earns a fully green pill."
                : "Completed tasks a day that earns a fully green pill.") {
                velocityStepper
            }
            .tutorialAnchor(TutorialAnchorID.settingsBoard)
            described("Completed todos leave the board after this long.") {
                stepper(
                    "Hide completed after", unit: "hours",
                    name: AgendaBoardSettingName.retireHours,
                    current: settings.retireHours, range: 1...720,
                    steps: [1, 2, 4, 6, 8, 12, 24, 36, 48, 72, 96, 168, 336, 720],
                    id: "setting-retire-hours"
                )
            }
            .tutorialAnchor(TutorialAnchorID.settingsBoard)
            described("By activity puts the projects you've worked on most recently first; manually keeps the order you drag cards into.") {
                Picker("Order projects", selection: Binding(
                    get: { textValue(AgendaBoardSettingName.boardSort, settings.boardSort) },
                    set: { send(AgendaBoardSettingName.boardSort, .text($0), wait: false) }
                )) {
                    Text("By activity").tag("activity")
                    Text("Manually").tag("manual")
                }
                .accessibilityIdentifier("setting-board-sort")
            }
        } header: {
            Text("Board")
        } footer: {
            Text(boardFooter)
        }
    }

    private var boardFooter: String {
        if !sync.store.pendingSettings.isEmpty || !drafts.isEmpty {
            return "Sending to the Mac…"
        }
        if !settings.fromMac {
            return "Showing the defaults until the Mac sends its settings. Open Agenda on the Mac, and update it if this stays."
        }
        return "These are the Mac's settings: changes here apply there too."
    }

    private var velocityStepper: some View {
        let name = AgendaBoardSettingName.velGoal
        let value = doubleValue(name, settings.velGoal)
        return Stepper {
            LabeledContent("Velocity goal") {
                Text("\(value.formatted(.number.precision(.fractionLength(1)))) \(points ? "pts" : "tasks")/day")
                    .monospacedDigit()
            }
        } onIncrement: {
            send(name, .double(min(20, ((value + 0.1) * 10).rounded() / 10)))
        } onDecrement: {
            send(name, .double(max(0.1, ((value - 0.1) * 10).rounded() / 10)))
        }
        .accessibilityIdentifier("setting-vel-goal")
    }

    private func stepper(
        _ title: String, unit: String, name: String, current: Int,
        range: ClosedRange<Int>, steps: [Int]? = nil, id: String
    ) -> some View {
        let value = intValue(name, current)
        return Stepper {
            LabeledContent(title) {
                Text("\(value) \(unit)").monospacedDigit()
            }
        } onIncrement: {
            let next = steps?.first { $0 > value } ?? value + 1
            send(name, .int(min(range.upperBound, next)))
        } onDecrement: {
            let next = steps?.last { $0 < value } ?? value - 1
            send(name, .int(max(range.lowerBound, next)))
        }
        .accessibilityIdentifier(id)
    }

    /// A control with its explanation under it, in one row.
    private func described<Control: View>(
        _ text: String, @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            control()
            Text(text)
                .font(.footnote)
                .foregroundStyle(AgendaPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    // MARK: This phone

    private var phoneSection: some View {
        Section {
            Picker("Appearance", selection: $appearance) {
                Text("Light").tag("light")
                Text("Auto").tag("auto")
                Text("Dark").tag("dark")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("setting-appearance")
            Toggle("Usage dials on the board", isOn: Binding(
                get: { !dockHidden },
                set: { dockHidden = !$0 }
            ))
            .accessibilityIdentifier("setting-usage-dials")
            NavigationLink {
                AgendaLabsView()
            } label: {
                LabeledContent("Labs", value: calendarOn ? "Calendar" : "Off")
            }
            .accessibilityIdentifier("settings-labs")
        } header: {
            Text("This iPhone")
        } footer: {
            Text("Auto follows the phone's light or dark setting. The dials can also be swiped off the board, and brought back from their tab. Labs has experimental features to try on this iPhone.")
        }
    }

    // MARK: On the Mac

    private var macSection: some View {
        Section {
            macRow("AI usage tracking", systemImage: "chart.bar", status: usageStatus)
            macRow("Claude usage limits", systemImage: "gauge.with.dots.needle.50percent", status: limitsStatus)
            macRow("Agent tools (MCP)", systemImage: "wrench.and.screwdriver", status: nil)
            macRow("Board rows", systemImage: "rectangle.split.1x2", status: "\(sync.store.rowDefinitions?.count ?? 4) rows")
        } header: {
            Text("On the Mac")
        } footer: {
            Text("These read files on the Mac or change its setup, so they're changed in Agenda's Settings there.")
        }
    }

    private var usageStatus: String {
        guard let summary = sync.store.usageSummary else { return "Not sent yet" }
        return summary.enabled ? "On" : "Off"
    }

    private var limitsStatus: String {
        guard let limits = sync.store.usageLimits else { return "Not connected" }
        return limits.providers.values.contains { !$0.isEmpty } ? "Connected" : "Not connected"
    }

    private func macRow(_ title: String, systemImage: String, status: String?) -> some View {
        LabeledContent {
            Text(status ?? "On the Mac")
                .foregroundStyle(AgendaPalette.muted)
        } label: {
            Label(title, systemImage: systemImage)
        }
    }

    // MARK: Values and sending

    private func intValue(_ name: String, _ current: Int) -> Int {
        if case .int(let value)? = drafts[name] { return value }
        return current
    }

    private func doubleValue(_ name: String, _ current: Double) -> Double {
        if case .double(let value)? = drafts[name] { return value }
        return current
    }

    private func boolValue(_ name: String, _ current: Bool) -> Bool {
        if case .bool(let value)? = drafts[name] { return value }
        return current
    }

    private func textValue(_ name: String, _ current: String) -> String {
        if case .text(let value)? = drafts[name] { return value }
        return current
    }

    /// Show `value` now; send it to the Mac once stepping pauses (or at
    /// once, for switches and pickers).
    private func send(_ name: String, _ value: AgendaSettingValue, wait: Bool = true) {
        AgendaHaptics.tap()
        drafts[name] = value
        sends[name]?.cancel()
        let sync = self.sync
        sends[name] = Task { @MainActor in
            if wait {
                try? await Task.sleep(for: .milliseconds(700))
                if Task.isCancelled { return }
            }
            guard AgendaEffectiveSettings.value(of: name, in: sync.store.settings) != value else {
                drafts[name] = nil
                return
            }
            sync.setSetting(name, value)
        }
    }
}

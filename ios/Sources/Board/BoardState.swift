import SwiftUI
import UIKit

/// Board zoom, as on the Mac: an optical zoom of the whole board. Every board
/// metric is multiplied by `zoom`, so zooming re-lays the rows out (more cards
/// fit) and text stays sharp at every size.
struct AgendaBoardScale: Equatable {
    static let minimumZoom: CGFloat = 0.4
    static let maximumZoom: CGFloat = 1.3
    /// Below this the board is an overview: a tap on a card zooms in to it
    /// instead of acting on a todo, so small targets can't be hit by mistake.
    static let interactiveZoom: CGFloat = 0.7
    static let cardWidth: CGFloat = 300

    var zoom: CGFloat = 1
    /// Dynamic Type, applied to text only (and capped, so a card stays a card).
    var typeFactor: CGFloat = 1
    /// The widest a card may be at 100%: the screen less the board's
    /// margins, so large text never pushes a card's buttons off screen.
    var maxCardWidth: CGFloat = .infinity

    var isInteractive: Bool { zoom >= Self.interactiveZoom - 0.001 }

    func s(_ value: CGFloat) -> CGFloat { value * zoom }

    func font(
        _ size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> Font {
        .system(size: size * zoom * typeFactor, weight: weight, design: design)
    }

    var cardWidth: CGFloat {
        min(Self.cardWidth * min(max(typeFactor, 1), 1.35), maxCardWidth) * zoom
    }

    /// Space between cards in a row, at 100%.
    static let cardGap: CGFloat = 14

    /// One card plus the gap after it: the distance between card edges.
    var cardStep: CGFloat { cardWidth + s(Self.cardGap) }

    static func clamp(_ zoom: CGFloat) -> CGFloat {
        min(maximumZoom, max(minimumZoom, zoom))
    }
}

private struct AgendaBoardScaleKey: EnvironmentKey {
    static let defaultValue = AgendaBoardScale()
}

/// The screen's leading and trailing safe areas, which the board runs under.
struct AgendaBoardSideInsets: Equatable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    init() {}

    init(_ insets: EdgeInsets) {
        leading = insets.leading
        trailing = insets.trailing
    }

    var total: CGFloat { leading + trailing }
}

private struct AgendaBoardSideInsetsKey: EnvironmentKey {
    static let defaultValue = AgendaBoardSideInsets()
}

extension EnvironmentValues {
    var agendaBoardSideInsets: AgendaBoardSideInsets {
        get { self[AgendaBoardSideInsetsKey.self] }
        set { self[AgendaBoardSideInsetsKey.self] = newValue }
    }

    var agendaBoardScale: AgendaBoardScale {
        get { self[AgendaBoardScaleKey.self] }
        set { self[AgendaBoardScaleKey.self] = newValue }
    }
}

struct AgendaTodoDeleteRequest: Identifiable {
    let todoID: String
    let text: String
    let descendantCount: Int
    var id: String { todoID }
}

/// Per-device board state the Mac keeps in localStorage: which sub-item
/// lists and Later lists are open. Plus the sheets and the one todo whose
/// text is being edited in place.
@MainActor
final class AgendaBoardController: ObservableObject {
    @Published var expandedTodoIDs: Set<String> {
        didSet { save(expandedTodoIDs, key: Self.expandedKey) }
    }
    @Published var openLaterProjectIDs: Set<String> {
        didSet { save(openLaterProjectIDs, key: Self.laterKey) }
    }
    @Published var showAllProjectIDs: Set<String> {
        didSet { save(showAllProjectIDs, key: Self.showAllKey) }
    }
    /// Others… lists are open by default; this holds the ones closed.
    @Published var closedOthersProjectIDs: Set<String> {
        didSet { save(closedOthersProjectIDs, key: Self.closedOthersKey) }
    }
    @Published var editingTodoID: String?
    /// The blank row open for a new todo, if any.
    @Published var inlineAdd: AgendaInlineAdd?
    /// The todo being dragged (its own object, so a drag redraws only the
    /// rows it touches).
    let drag = AgendaTodoDrag()
    @Published var editDraft: AgendaTodoEditDraft?
    @Published var deleteRequest: AgendaTodoDeleteRequest?
    @Published var projectSheetID: String?
    @Published var toast: String?
    /// The calendar (Labs), open on a day.
    @Published var calendarRoute: AgendaCalendarRoute?
    /// Picking a todo's day or deadline from its date menu.
    @Published var datePick: AgendaDatePickRequest?
    private var toastTask: Task<Void, Never>?

    private static let expandedKey = "agenda.mobile.expandedTodos"
    private static let laterKey = "agenda.mobile.openLater"
    private static let showAllKey = "agenda.mobile.showAllTodos"
    private static let closedOthersKey = "agenda.mobile.closedOthers"

    init() {
#if DEBUG
        // UI tests start from a clean board state.
        if UserDefaults.standard.bool(forKey: "AgendaResetBoardState") {
            for key in [Self.expandedKey, Self.laterKey, Self.showAllKey, Self.closedOthersKey, "agenda.mobile.boardZoom",
                        "AgendaPaceDockHidden", "AgendaUsageWindowDays", "AgendaAppearance",
                        AgendaCalendarLab.key] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
#endif
        expandedTodoIDs = Self.load(Self.expandedKey)
        openLaterProjectIDs = Self.load(Self.laterKey)
        showAllProjectIDs = Self.load(Self.showAllKey)
        closedOthersProjectIDs = Self.load(Self.closedOthersKey)
    }

    func toggleOthers(_ projectID: String) {
        if closedOthersProjectIDs.contains(projectID) {
            closedOthersProjectIDs.remove(projectID)
        } else {
            closedOthersProjectIDs.insert(projectID)
        }
    }

    func toggleExpanded(_ todoID: String) {
        if expandedTodoIDs.contains(todoID) {
            expandedTodoIDs.remove(todoID)
        } else {
            expandedTodoIDs.insert(todoID)
        }
    }

    func toggleLater(_ projectID: String) {
        if openLaterProjectIDs.contains(projectID) {
            openLaterProjectIDs.remove(projectID)
        } else {
            openLaterProjectIDs.insert(projectID)
        }
    }

    func toggleShowAll(_ projectID: String) {
        if showAllProjectIDs.contains(projectID) {
            showAllProjectIDs.remove(projectID)
        } else {
            showAllProjectIDs.insert(projectID)
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { toast = message }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { self?.toast = nil }
        }
    }

    private func save(_ value: Set<String>, key: String) {
        UserDefaults.standard.set(Array(value).sorted(), forKey: key)
    }

    private static func load(_ key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }
}

enum AgendaHaptics {
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func tick() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

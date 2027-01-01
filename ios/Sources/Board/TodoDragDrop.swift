import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A todo dragged on the board. Its own type, so text dragged in from
    /// another app is never taken for one.
    static let agendaTodo = UTType(exportedAs: "com.willschulz.agenda.todo")
}

/// The todo being dragged. Kept in memory rather than read back from the
/// drag's data, which arrives a moment after the drop.
@MainActor
@Observable
final class AgendaTodoDrag {
    /// Picked up. Also set when a touch and hold only opens the menu, so
    /// nothing is drawn from it.
    @ObservationIgnored private(set) var liftedID: String?
    /// Over a place to drop it: its own row fades while this is set.
    private(set) var movingID: String?
    /// Over another todo's row: its own row closes up, so the gap where it
    /// would land takes its space and the rest of the list stays still.
    private(set) var closedID: String?
    /// The lifted row's height, which the gap takes.
    @ObservationIgnored private(set) var liftedHeight: CGFloat = 0
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    func lift(_ todoID: String, height: CGFloat) -> NSItemProvider {
        liftedID = todoID
        liftedHeight = height
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.agendaTodo.identifier,
            visibility: .ownProcess
        ) { done in
            done(Data(todoID.utf8), nil)
            return nil
        }
        return provider
    }

    /// Over a row (`rowID`) or another place to drop.
    func entered(rowID: String? = nil) {
        clearTask?.cancel()
        if movingID != liftedID { movingID = liftedID }
        if let rowID, rowID != liftedID, closedID != liftedID {
            withAnimation(.snappy(duration: 0.2)) { closedID = liftedID }
        }
    }

    /// Left a row; the next one usually follows at once.
    func exited() {
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.2)) {
                self?.movingID = nil
                self?.closedID = nil
            }
        }
    }

    func ended() {
        clearTask?.cancel()
        liftedID = nil
        movingID = nil
        closedID = nil
    }
}

/// Where on a row a dragged todo is.
enum AgendaRowDropZone: Equatable {
    case above, inside, below

    /// The middle third makes a sub-item. `y` is in the row without its gap.
    static func at(y: CGFloat, height: CGFloat, canNest: Bool) -> AgendaRowDropZone {
        guard height > 0 else { return .above }
        if canNest, y > height * 0.35, y < height * 0.65 { return .inside }
        return y < height / 2 ? .above : .below
    }
}

/// What a row shows while a todo is dragged over it.
struct AgendaRowDropState: Equatable {
    var zone: AgendaRowDropZone?
    /// The gap the todo would land in. It stays open while the finger is on
    /// the row's middle: closing it there would slide the row out from under
    /// the finger.
    var gap: VerticalEdge?
    /// The todo would become a sub-item of this row.
    var nests = false
}

/// The row's height without its gap, kept without redrawing anything.
final class AgendaRowHeight {
    var value: CGFloat = 0
}

struct AgendaRowDropDelegate: DropDelegate {
    let drag: AgendaTodoDrag
    let todoID: String
    let height: AgendaRowHeight
    let canNest: Bool
    @Binding var state: AgendaRowDropState
    /// Whether it can be dropped there (back where it was included).
    let allows: (String, AgendaRowDropZone) -> Bool
    let drop: (String, AgendaRowDropZone) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        drag.liftedID != nil && info.hasItemsConforming(to: [.agendaTodo])
    }

    func dropEntered(info: DropInfo) {
        // (Not over another project's row, where it can't land.)
        let lands = drag.liftedID.map { id in
            [AgendaRowDropZone.above, .inside, .below].contains { allows(id, $0) }
        } ?? false
        drag.entered(rowID: lands ? todoID : nil)
        update(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        drag.exited()
        withAnimation(.snappy(duration: 0.2)) { state = AgendaRowDropState() }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let id = drag.liftedID else { return false }
        let zone = zone(info)
        var dropped = false
        withAnimation(.snappy(duration: 0.28)) {
            state = AgendaRowDropState()
            drag.ended()
            dropped = drop(id, zone)
        }
        return dropped
    }

    private func zone(_ info: DropInfo) -> AgendaRowDropZone {
        .at(
            y: info.location.y - (state.gap == .top ? drag.liftedHeight : 0),
            height: height.value,
            canNest: canNest
        )
    }

    private func update(_ info: DropInfo) {
        // Over its own row there is nothing to show: it's where it was.
        guard let id = drag.liftedID, id != todoID else { return }
        let zone = zone(info)
        guard zone != state.zone else { return }
        let allowed = allows(id, zone)
        var next = state
        next.zone = zone
        next.nests = zone == .inside && allowed
        switch zone {
        case .above: next.gap = allowed ? .top : nil
        case .below: next.gap = allowed ? .bottom : nil
        case .inside: break
        }
        if allowed, next.gap != state.gap || next.nests != state.nests { AgendaHaptics.tick() }
        withAnimation(.snappy(duration: 0.2)) { state = next }
    }
}

/// A single place to drop a todo: Later…, an empty list, a list's end.
struct AgendaSlotDropDelegate: DropDelegate {
    let drag: AgendaTodoDrag
    @Binding var targeted: Bool
    let drop: (String) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        drag.liftedID != nil && info.hasItemsConforming(to: [.agendaTodo])
    }

    func dropEntered(info: DropInfo) {
        drag.entered()
        targeted = true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        drag.exited()
        targeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let id = drag.liftedID else { return false }
        var dropped = false
        withAnimation(.snappy(duration: 0.28)) {
            targeted = false
            drag.ended()
            dropped = drop(id)
        }
        return dropped
    }
}

/// Dropping here puts a todo at the end of the project's main list.
struct AgendaListEndDrop: ViewModifier {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    let projectID: String
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .background(targeted ? AgendaPalette.accentSoft : Color.clear)
            .onDrop(of: [.agendaTodo], delegate: AgendaSlotDropDelegate(
                drag: board.drag, targeted: $targeted
            ) { id in
                sync.dropTodo(id, in: projectID, intent: .root(forLater: false), board: board)
            })
    }
}

extension MobileSyncController {
    /// Move a dragged todo, saying why when it can't go there. Returns
    /// whether it moved.
    func dropTodo(
        _ todoID: String,
        in projectID: String,
        intent: AgendaStructureDropIntent,
        board: AgendaBoardController
    ) -> Bool {
        guard
            let moved = store.todos.first(where: { $0.id == todoID }),
            moved.projectID == projectID,
            !moved.completed
        else {
            board.showToast("Todos move within their own project")
            return false
        }
        do {
            _ = try AgendaStructurePlanner.plan(
                todos: store.todos.filter { $0.projectID == projectID },
                movedID: todoID,
                intent: intent
            )
        } catch AgendaStructurePlannerError.noChange {
            return false
        } catch {
            board.showToast(error.localizedDescription)
            return false
        }
        AgendaHaptics.tap()
        moveTodo(projectID: projectID, todoID: todoID, intent: intent)
        return true
    }
}

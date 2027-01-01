import SwiftUI

/// A blank row open on the board for a new todo, in the place it will have.
struct AgendaInlineAdd: Equatable {
    enum Place: Equatable {
        /// At the end of this todo's sub-items.
        case under(String)
        /// Right below this todo, in the same list.
        case below(String)
    }

    let projectID: String
    var place: Place

    var intent: AgendaStructureDropIntent {
        switch place {
        case let .under(id): .childOf(id)
        case let .below(id): .after(id)
        }
    }
}

/// The blank row. Return adds the todo and opens the next one below it;
/// Return on an empty row, or a tap elsewhere, closes it (saving any text).
struct AgendaInlineAddRow: View {
    @EnvironmentObject private var sync: MobileSyncController
    @EnvironmentObject private var board: AgendaBoardController
    @Environment(\.agendaBoardScale) private var scale
    let adding: AgendaInlineAdd
    let depth: Int
    @State private var text = ""
    @FocusState private var focused: Bool

    private static let sessionID = "inline-add"

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Circle()
                .strokeBorder(AgendaPalette.border, lineWidth: max(1, scale.s(1.5)))
                .frame(width: scale.s(18), height: scale.s(18))
                .padding(.top, scale.s(9))
                .frame(width: scale.s(42))
            TextField(isSubItem ? "New sub-item" : "New todo", text: $text, axis: .vertical)
                .font(scale.font(14))
                .foregroundStyle(AgendaPalette.text)
                .focused($focused)
                .submitLabel(.next)
                .padding(.top, scale.s(8))
                .padding(.bottom, scale.s(10))
                .accessibilityIdentifier("inline-add-field")
            Spacer(minLength: 0).frame(width: scale.s(14))
        }
        .padding(.leading, scale.s(CGFloat(min(depth, 4)) * 18))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AgendaPalette.accentSoft)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AgendaPalette.softBorder).frame(height: 1)
        }
        .onChange(of: text) { _, value in
            // Return in a vertical field inserts a newline: that's "next".
            guard value.contains(where: \.isNewline) else { return }
            let returned = value.last?.isNewline == true
            text = value.split(whereSeparator: \.isNewline).joined(separator: " ")
            if returned { next() }
        }
        .onAppear {
            sync.beginTyping(sessionID: Self.sessionID)
            // Once the menu that opened this row has let go of the screen.
            DispatchQueue.main.async { focused = true }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { finish() }
        }
        .onDisappear {
            _ = add()
            sync.endTyping(sessionID: Self.sessionID)
        }
    }

    private var isSubItem: Bool {
        if case .under = adding.place { return true }
        return depth > 0
    }

    private func next() {
        guard let created = add() else {
            finish()
            return
        }
        // The next one goes below this one. (Sub-items already add at the end.)
        if case .below = adding.place, board.inlineAdd == adding {
            board.inlineAdd?.place = .below(created)
        }
    }

    private func finish() {
        _ = add()
        if board.inlineAdd == adding { board.inlineAdd = nil }
    }

    private func add() -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        guard !value.isEmpty else { return nil }
        AgendaHaptics.tap()
        return sync.createTodo(projectID: adding.projectID, text: value, at: adding.intent)
    }
}

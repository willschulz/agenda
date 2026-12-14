import SwiftUI
import UIKit

/// Lets the system's shake-to-undo alert ("Undo Delete …") reach the board.
///
/// iOS shows that alert only when something is first responder: it asks the
/// first responder for its undo manager. A SwiftUI board has none unless a
/// text field is being edited, so this invisible view takes the role
/// whenever nothing else holds it, and hands it straight back to any text
/// field. Its undo manager is the window's, the same one SwiftUI's
/// `undoManager` environment value gives the board.
struct AgendaShakeToUndoAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: Anchor, context: Context) {}

    final class Anchor: UIView {
        private var observers: [NSObjectProtocol] = []

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            if observers.isEmpty {
                let center = NotificationCenter.default
                let names: [Notification.Name] = [
                    UITextField.textDidEndEditingNotification,
                    UITextView.textDidEndEditingNotification,
                    UIResponder.keyboardDidHideNotification,
                    UIApplication.didBecomeActiveNotification,
                ]
                observers = names.map {
                    center.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                        // After the text field has finished resigning.
                        DispatchQueue.main.async { self?.claim() }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in self?.claim() }
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        /// Become first responder unless someone is typing.
        func claim() {
            guard let window, !isFirstResponder else { return }
            let windows = window.windowScene?.windows ?? [window]
            guard !windows.contains(where: { Self.isTyping(in: $0) }) else { return }
            becomeFirstResponder()
        }

        private static func isTyping(in view: UIView) -> Bool {
            if view.isFirstResponder, view is UITextInput { return true }
            return view.subviews.contains { isTyping(in: $0) }
        }
    }
}

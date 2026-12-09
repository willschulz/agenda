import SwiftUI
import UIKit

/// Tapping anywhere that isn't a text field ends typing: the keyboard goes
/// away and an in-place edit is saved, as the keyboard's Done key does.
/// The tap still reaches whatever was under it, and a drag (scrolling)
/// leaves the keyboard up.
struct AgendaTapAwayEndsEditing: UIViewRepresentable {
    func makeUIView(context: Context) -> Installer {
        let view = Installer()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Installer, context: Context) {}

    final class Installer: UIView, UIGestureRecognizerDelegate {
        private weak var installedOn: UIWindow?
        private lazy var recognizer: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            tap.name = "agenda-tap-away-ends-editing"
            return tap
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, installedOn !== window else { return }
            installedOn?.removeGestureRecognizer(recognizer)
            window.addGestureRecognizer(recognizer)
            installedOn = window
        }

        @objc private func tapped() {
            installedOn?.endEditing(true)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            guard Self.isTyping(in: installedOn) else { return false }
            // Taps in a text field move the cursor or start editing there.
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private static func isTyping(in window: UIWindow?) -> Bool {
            guard let window else { return false }
            return firstResponder(in: window) != nil
        }

        private static func firstResponder(in view: UIView) -> UIView? {
            if view.isFirstResponder, view is UITextInput { return view }
            for subview in view.subviews {
                if let found = firstResponder(in: subview) { return found }
            }
            return nil
        }
    }
}

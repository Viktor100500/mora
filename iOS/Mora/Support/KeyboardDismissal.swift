import SwiftUI
import UIKit

/// Hides the keyboard when the user taps anywhere outside a text field, on every screen
/// and sheet. A number pad has no Return key, so without this it could not be closed.
///
/// One tap recognizer on the window. It never cancels the touch, so buttons, rows and
/// message words still get their tap, and it ignores taps on text fields themselves so
/// moving between fields or placing the cursor keeps the keyboard. The keyboard lives in
/// its own window, so its keys never reach this recognizer.
struct KeyboardDismissal: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ uiView: Probe, context: Context) {}

    /// A zero-size view that installs the recognizer once its window is known.
    final class Probe: UIView {
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, !(window.gestureRecognizers ?? []).contains(where: { $0.name == Recognizer.name }) else { return }
            window.addGestureRecognizer(Recognizer())
        }
    }

    final class Recognizer: UITapGestureRecognizer, UIGestureRecognizerDelegate {
        static let name = "mora.keyboard-dismissal"

        init() {
            super.init(target: nil, action: nil)
            addTarget(self, action: #selector(tapped))
            name = Self.name
            cancelsTouchesInView = false
            delaysTouchesEnded = false
            delegate = self
        }

        @objc private func tapped() { view?.endEditing(true) }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

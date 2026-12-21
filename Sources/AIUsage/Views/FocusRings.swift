import SwiftUI
import AppKit

extension View {
    func withoutFocusRings() -> some View {
        focusEffectDisabled().background(WindowFocusObserver())
    }
}

// SwiftUI's focus effect and the rings drawn by native AppKit controls are independent.
private struct WindowFocusObserver: NSViewRepresentable {
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ nsView: Observer, context: Context) {}

    final class Observer: NSView {
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = window?.observe(\.firstResponder, options: [.initial, .new]) { window, _ in
                MainActor.assumeIsolated {
                    guard let view = window.firstResponder as? NSView else { return }
                    // A shared field editor can receive focus on behalf of a text field.
                    if let editor = view as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
                        Self.hideRing(on: field)
                    }
                    Self.hideRing(on: view)
                }
            }
        }

        private static func hideRing(on view: NSView) {
            guard view.focusRingType != .none else { return }
            view.focusRingType = .none
            view.noteFocusRingMaskChanged()
        }
    }
}

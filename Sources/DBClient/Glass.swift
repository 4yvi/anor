import AppKit
import SwiftUI

/// What lies under the panels: smoked Liquid Glass that shows the desktop through.
struct WindowBackdrop: NSViewRepresentable {
    /// Lets the window behind the content through while it is on screen.
    final class View: NSGlassEffectView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isOpaque = false
            window?.backgroundColor = .clear
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                window?.isOpaque = true
                window?.backgroundColor = .windowBackgroundColor
            }
        }

        // Clicks on the empty parts belong to the window.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.style = .clear
        // Square, and laid past the edges of the window, which rounds the corners itself.
        view.cornerRadius = 0
        // Enough of a tint to keep the labels on the glass readable over any desktop.
        view.tintColor = NSColor(red: 0.02, green: 0.03, blue: 0.04, alpha: 0.62)
        return view
    }

    func updateNSView(_ view: View, context: Context) {}
}

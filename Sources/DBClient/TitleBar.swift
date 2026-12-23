import AppKit
import SwiftUI

/// The empty parts of the top edge behave as a title bar: drag moves the window, a double click zooms it.
/// The content is drawn under the hidden title bar and would otherwise swallow both.
struct TitleBarArea: NSViewRepresentable {
    /// Down to the bottom of `ScreenHeader`: the padding of the screen and the header itself.
    static let height: CGFloat = 62

    final class View: NSView {
        private var monitor: Any?

        isolated deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        // The first click on a window in the background counts too, as on a real title bar.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // In the hidden title bar itself the window starts a drag before any view gets `mouseDown`,
        // so double clicks are caught on their way to the window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handleDoubleClick(event) == true ? nil : event
            }
        }

        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

        private func handleDoubleClick(_ event: NSEvent) -> Bool {
            guard event.clickCount == 2, let window, event.window === window, window.attachedSheet == nil,
                  // A system title bar ignores double clicks in full screen.
                  !window.styleMask.contains(.fullScreen),
                  window.contentView?.superview?.hitTest(event.locationInWindow) === self else { return false }
            // Follows "Double-click a window's title bar to" from System Settings.
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
            return true
        }
    }

    func makeNSView(context: Context) -> View { View() }
    func updateNSView(_ view: View, context: Context) {}
}

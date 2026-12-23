import SwiftUI

/// A button on a plain fill. System glass fades when the window loses focus; this looks the same either way.
struct PanelButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration)
    }

    /// A view of its own, so that it can follow the pointer and whether the button is enabled.
    private struct Label: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 30)
                .background(Theme.panelFill, in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(isHovered && isEnabled ? 0.11 : 0))
                        .strokeBorder(.primary.opacity(0.10))
                }
                .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovered)
        }
    }
}

extension ButtonStyle where Self == PanelButtonStyle {
    static var panel: PanelButtonStyle { PanelButtonStyle() }
}

import AppKit
import SwiftUI

/// What the About window says about this app.
struct AboutInfo {
    let name = "Anor"
    let summary = "A free native database client for macOS."
    let author = "Alexey Trofimov"
    let site = URL(string: "https://4yvi.ru")!
    let source = URL(string: "https://github.com/4yvi/anor")!
    let issues = URL(string: "https://github.com/4yvi/anor/issues")!
    let notices = URL(string: "https://github.com/4yvi/anor/blob/main/THIRD_PARTY_NOTICES.md")!
}

/// The only About window. A panel: Esc closes it, and it is neither restored nor listed in the Window menu.
@MainActor
enum AboutWindow {
    private static var panel: NSPanel?

    static func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible { panel.center() }
        panel.makeKeyAndOrderFront(nil)
    }

    static func close() { panel?.performClose(nil) }

    private static func makePanel() -> NSPanel {
        let info = AboutInfo()
        let content = NSHostingView(rootView: AboutView(info: info))
        // The scene goes under the transparent title bar.
        content.safeAreaRegions = []
        let panel = AboutPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                               styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        panel.title = "About \(info.name)"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(AboutView.background)
        panel.contentView = content
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        // Opens where the user is, also over a full-screen window.
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        return panel
    }
}

/// Takes the place of the main window too: Edit > Paste looks for a target there as well, and would find the query editor.
private final class AboutPanel: NSPanel {
    override var canBecomeMain: Bool { true }
}

private struct AboutView: View {
    static let background = Color(red: 0x1d / 255, green: 0x1f / 255, blue: 0x23 / 255)
    private static let text = Color(red: 0xf2 / 255, green: 0xf3 / 255, blue: 0xf4 / 255)
    private static let dim = Color(red: 0xa9 / 255, green: 0xae / 255, blue: 0xb5 / 255)
    private static let width: CGFloat = 460

    let info: AboutInfo

    /// There is no version without an app bundle, as in `swift run`.
    private var version: String {
        let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return number.map { "Version \($0)" } ?? "Development build"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Mascot()
                // Whole points, so that the bottom edge stays sharp.
                .frame(width: Self.width,
                       height: (Self.width * CGFloat(MascotFrame.height) / CGFloat(MascotFrame.width)).rounded())
            details.padding(EdgeInsets(top: 20, leading: 24, bottom: 22, trailing: 24))
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 14))
        .foregroundStyle(Self.text)
        .background(Self.background)
        // The panel does this itself, but not while a link has the keyboard focus.
        .onExitCommand { AboutWindow.close() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(info.name).font(.system(size: 24, weight: .bold)).frame(minHeight: 28)
                        .accessibilityAddTraits(.isHeader)
                    Text(version).foregroundStyle(Self.dim).textSelection(.enabled).frame(minHeight: 20)
                }
            }
            Text(info.summary).lineSpacing(3).frame(minHeight: 20)
            VStack(alignment: .leading, spacing: 12) {
                Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
                HStack(spacing: 0) {
                    Text("Made by \(Text(info.author).fontWeight(.semibold)), ")
                    Link(info.site.host() ?? info.site.absoluteString, destination: info.site)
                        .buttonStyle(AboutLinkStyle())
                }
                .frame(minHeight: 20)
            }
            .padding(.bottom, 12)
            HStack(spacing: 8) {
                Link("Source code", destination: info.source)
                Link("Report a bug", destination: info.issues)
            }
            .buttonStyle(AboutButtonStyle())
            HStack(spacing: 0) {
                Text("Free and open source, MIT license. ").foregroundStyle(Self.dim)
                Link("Third-party components", destination: info.notices).buttonStyle(AboutLinkStyle())
            }
            .font(.system(size: 13))
            .frame(minHeight: 19)
        }
    }
}

/// Green text, underlined under the pointer.
private struct AboutLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    private struct Label: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .underline(isHovered)
                .foregroundStyle(Color(red: 0x7d / 255, green: 1, blue: 0xb8 / 255))
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(.rect)
                .onHover { isHovered = $0 }
                .pointerStyle(.link)
        }
    }
}

private struct AboutButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    private struct Label: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .fontWeight(.medium)
                .padding(.horizontal, 14)
                .frame(minHeight: 34)
                .background(.white.opacity(isHovered ? 0.14 : 0.08), in: .capsule)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
        }
    }
}

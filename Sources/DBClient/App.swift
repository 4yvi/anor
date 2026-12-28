import DBCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationWillTerminate(_ notification: Notification) { SSHTunnel.closeAll() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct DBClientApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 960, minHeight: 620)
        }
        .defaultSize(width: 1240, height: 800)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About \(AboutInfo().name)") { AboutWindow.show() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Database…") { model.chooseDatabase() }
                    .keyboardShortcut("o")
                Button("Add Database…") { model.draft = ConnectionDraft() }
                    .keyboardShortcut("n")
                Button("Refresh") { model.reload() }
                    .keyboardShortcut("r")
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            if model.showSidebar {
                // A floating panel below the window buttons. NavigationSplitView draws an edge-to-edge sidebar.
                Sidebar()
                    .frame(width: 270)
                    // A plain fill: tinted system glass changes its colour when the window loses focus.
                    .background(Theme.sidebarFill, in: .rect(cornerRadius: 22))
                    .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.08)) }
                    .padding(EdgeInsets(top: 52, leading: 10, bottom: 10, trailing: 0))
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            Group {
                if model.screen == .connections || model.connection == nil {
                    ConnectionsScreen()
                } else {
                    switch model.screen {
                    case .table where model.table != nil: TableScreen()
                    default: DatabaseScreen()
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .overlay(alignment: .topLeading) {
            Button("Toggle sidebar", systemImage: "sidebar.leading") {
                withAnimation { model.showSidebar.toggle() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
            .keyboardShortcut("s", modifiers: [.command, .control])
            // Same vertical centre as the window buttons.
            .frame(height: 32)
            .padding(.leading, 86)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(alignment: .top) { TitleBarArea().frame(height: TitleBarArea.height).ignoresSafeArea() }
        // Laid past the edges, so that the window's own rounding cuts the corners.
        .background(WindowBackdrop().padding(-40).ignoresSafeArea())
        .alert("Something went wrong", isPresented: Binding(get: { model.failure != nil },
                                                            set: { if !$0 { model.failure = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.failure ?? "")
        }
        .sheet(item: $model.draft) { AddDatabaseSheet(draft: $0).environment(model) }
        .task { await model.start() }
    }
}

/// Large title with an engine badge; screen actions sit on the right.
struct ScreenHeader<Actions: View>: View {
    @Environment(AppModel.self) private var model
    let title: String
    let subtitle: String
    var engine: Engine?
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            // Clicks on the labels go to the `TitleBarArea` below.
            Group {
                if let engine { EngineBadge(engine: engine, size: 40) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.title.weight(.semibold)).lineLimit(1)
                    Text(subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .allowsHitTesting(false)
            Spacer()
            HStack(spacing: 8) { actions }.buttonStyle(.panel)
        }
        // Leaves room for the window buttons when the sidebar is hidden.
        .padding(.leading, model.showSidebar ? 4 : 128)
        .frame(height: 48)
    }
}

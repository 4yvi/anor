import AppKit
import DBCore
import SwiftUI

/// NSTextView with highlighting: SwiftUI's TextEditor cannot colour ranges and substitutes smart quotes.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    let language: ConsoleLanguage

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.insertionPointColor = .labelColor
        view.textContainerInset = NSSize(width: 4, height: 8)
        view.setAccessibilityLabel("Console input")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text { view.string = text }
        Self.highlight(view, language: language)
    }

    static func highlight(_ view: NSTextView, language: ConsoleLanguage) {
        guard let storage = view.textStorage, !view.hasMarkedText() else { return }
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        view.typingAttributes = base
        storage.beginEditing()
        storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
        for token in language.tokens(in: view.string) {
            let color: NSColor = switch token.kind {
            case .keyword: .systemPink
            case .string: .systemGreen
            case .number: .systemOrange
            case .comment: .secondaryLabelColor
            }
            storage.addAttribute(.foregroundColor, value: color, range: token.range)
        }
        storage.endEditing()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor

        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            CodeEditor.highlight(view, language: parent.language)
        }
    }
}

struct CheatSheet: View {
    let language: ConsoleLanguage
    let insert: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(language.rawValue).font(.headline)
            Text("Click a command to add it to the console.").font(.callout).foregroundStyle(.secondary)
                .padding(.bottom, 6)
            ForEach(language.cheatSheet) { command in
                Button {
                    insert(command.example)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(command.summary).font(.callout).foregroundStyle(.secondary)
                        Text(command.example).font(.system(size: 12, design: .monospaced))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

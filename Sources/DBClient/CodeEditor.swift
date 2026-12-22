import AppKit
import DBCore
import SwiftUI

/// NSTextView with highlighting: SwiftUI's TextEditor cannot colour ranges and substitutes smart quotes.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    let language: ConsoleLanguage
    /// Text, cursor and whether the list was asked for.
    let suggest: (String, Int, Bool) -> Completion?
    @Binding var popup: CompletionPopup?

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

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor

        init(_ parent: CodeEditor) { self.parent = parent }

        /// Set while a suggestion is being inserted, so that it does not open the list again.
        private var isAccepting = false

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            CodeEditor.highlight(view, language: parent.language)
            if !isAccepting && !view.hasMarkedText() { offer(in: view, requested: false) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let popup = parent.popup else { return }
            if view.selectedRange() != NSRange(location: NSMaxRange(popup.completion.range), length: 0) {
                parent.popup = nil
            }
        }

        func textDidEndEditing(_ notification: Notification) { parent.popup = nil }

        /// ↑↓ choose, ⇥ and ↩ insert, Esc closes the list or asks for it.
        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            let asks = command == #selector(NSResponder.cancelOperation(_:))
                || command == #selector(NSStandardKeyBindingResponding.complete(_:))
            guard var popup = parent.popup else {
                if asks { offer(in: view, requested: true) }
                return asks
            }
            let count = popup.completion.items.count
            switch command {
            case #selector(NSResponder.moveDown(_:)): popup.selected = (popup.selected + 1) % count
            case #selector(NSResponder.moveUp(_:)): popup.selected = (popup.selected + count - 1) % count
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:)):
                popup.accept(popup.selected)
                return true
            default:
                if asks { parent.popup = nil }
                return asks
            }
            parent.popup = popup
            return true
        }

        private func offer(in view: NSTextView, requested: Bool) {
            let selection = view.selectedRange()
            guard selection.length == 0,
                  let completion = parent.suggest(view.string, selection.location, requested),
                  let window = view.window, let scroll = view.enclosingScrollView else {
                parent.popup = nil
                return
            }
            // Where the word starts, in the editor's coordinates with the origin at the top left.
            let start = NSRange(location: completion.range.location, length: 0)
            let onScreen = view.firstRect(forCharacterRange: start, actualRange: nil)
            var caret = scroll.convert(window.convertFromScreen(onScreen), from: nil)
            if !scroll.isFlipped { caret.origin.y = scroll.bounds.height - caret.maxY }
            parent.popup = CompletionPopup(completion: completion, caret: caret.origin) { [weak self, weak view] index in
                guard let self, let view, completion.items.indices.contains(index) else { return }
                isAccepting = true
                view.insertText(completion.items[index].insert, replacementRange: completion.range)
                isAccepting = false
                parent.popup = nil
            }
        }
    }
}

/// An open list of suggestions.
struct CompletionPopup {
    let completion: Completion
    var selected = 0
    let caret: CGPoint
    let accept: (Int) -> Void
}

/// The list itself, above the word being typed: the console input is at the bottom of the window.
struct CompletionList: View {
    let popup: CompletionPopup

    private static let rowHeight: CGFloat = 24
    private var height: CGFloat { CGFloat(min(popup.completion.items.count, 8)) * Self.rowHeight + 8 }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(popup.completion.items.enumerated()), id: \.offset) { index, item in
                        row(item, isSelected: index == popup.selected) { popup.accept(index) }
                    }
                }
                .padding(4)
            }
            .onChange(of: popup.selected) { proxy.scrollTo(popup.selected) }
        }
        .frame(width: 340, height: height)
        .background(Color(red: 0.09, green: 0.10, blue: 0.11), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.14)))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
        .offset(x: max(0, popup.caret.x - 30), y: popup.caret.y - height - 4)
    }

    private func row(_ item: Completion.Item, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol(item.kind)).frame(width: 16).foregroundStyle(.secondary)
                Text(item.label).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                Spacer()
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background(isSelected ? Theme.selection.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func symbol(_ kind: Completion.Kind) -> String {
        switch kind {
        case .column: "rectangle.split.3x1"
        case .alias: "at"
        case .table: "tablecells"
        case .keyword: "textformat"
        }
    }
}

struct CheatSheet: View {
    let language: ConsoleLanguage
    let engine: Engine
    let insert: (String) -> Void

    var body: some View {
        ScrollView { list }.frame(width: 460, height: 520)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(language == .sql ? "\(engine.rawValue) SQL" : language.rawValue).font(.headline)
            Text("Click a command to add it to the console.").font(.callout).foregroundStyle(.secondary)
                .padding(.bottom, 6)
            ForEach(language.cheatSheet(for: engine)) { command in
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
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

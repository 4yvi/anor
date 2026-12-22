import SwiftUI

/// A gently pulsing opacity, still when the user asks for reduced motion.
private struct Pulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.phaseAnimator([1.0, 0.4]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.8) }
        }
    }
}

/// A grey bar where a value will appear.
private struct Bar: View {
    var width: CGFloat?
    var height: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: height / 2)
            .fill(Color.white.opacity(0.09))
            .frame(width: width, height: height)
    }
}

/// Stands for one value, such as a number on a card.
struct SkeletonValue: View {
    var body: some View {
        Bar(width: 90, height: 22)
            .frame(height: 34, alignment: .center)
            .modifier(Pulse())
            .accessibilityLabel("Loading")
    }
}

/// Stands for text that reports a running action.
struct PendingLabel: View {
    let text: String

    var body: some View {
        Text(text).foregroundStyle(.secondary).modifier(Pulse())
    }
}

/// The shape of what is being loaded, so that nothing jumps when it arrives.
struct Skeleton: View {
    enum Shape {
        /// The list of tables on the database screen.
        case list
        /// Rows and columns of the data grid.
        case grid
        /// Table names in the sidebar.
        case sidebar
    }

    let shape: Shape

    /// Uneven widths read as text; fixed ones keep the picture still between redraws.
    private static let widths: [CGFloat] = [120, 84, 150, 96, 132, 72, 110, 140]

    private func width(_ index: Int) -> CGFloat { Self.widths[index % Self.widths.count] }

    var body: some View {
        Group {
            switch shape {
            case .list: rows(6, spacing: 2, content: listRow)
            case .grid: rows(14, spacing: 0, content: gridRow)
            case .sidebar: rows(6, spacing: 2, content: sidebarRow)
            }
        }
        .modifier(Pulse())
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    private func rows<Row: View>(_ count: Int, spacing: CGFloat, content: @escaping (Int) -> Row) -> some View {
        VStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { content($0) }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func listRow(_ index: Int) -> some View {
        HStack {
            Bar(width: width(index))
            Spacer()
            Bar(width: 160 - CGFloat(index) * 22, height: 6).frame(width: 160, alignment: .trailing)
            Bar(width: 44).frame(width: 110, alignment: .trailing)
            Bar(width: 18).frame(width: 90, alignment: .trailing)
            Bar(width: 52).frame(width: 100, alignment: .trailing)
        }
        .padding(10)
        .frame(height: 38)
        .background(Theme.wellFill, in: .rect(cornerRadius: 10))
    }

    private func gridRow(_ index: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<5, id: \.self) { column in
                Bar(width: width(index + column * 3) * (index == 0 ? 0.5 : 0.75))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
    }

    private func sidebarRow(_ index: Int) -> some View {
        HStack(spacing: 10) {
            Bar(width: 16, height: 14).frame(width: 26)
            Bar(width: width(index) * 0.8)
            Spacer()
            Bar(width: 28)
        }
        .padding(6)
        .frame(height: 30)
    }
}

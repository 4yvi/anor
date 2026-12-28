import AppKit
import SwiftUI

/// The hooded mascot under a rain of code, drawn as pixel art.
struct Mascot: View {
    /// Shown when nothing moves: the eyes are open.
    private static let stillTick = 5
    private static let interval = 0.14

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isOnScreen = false

    var body: some View {
        Group {
            if isOnScreen, !reduceMotion {
                TimelineView(.periodic(from: .now, by: Self.interval)) { context in
                    picture(tick: Int(context.date.timeIntervalSinceReferenceDate / Self.interval))
                }
            } else {
                picture(tick: Self.stillTick)
            }
        }
        .background(WindowVisibility(isOnScreen: $isOnScreen))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func picture(tick: Int) -> some View {
        if let image = MascotFrame(tick: tick).image {
            // One image pixel per cell, scaled without smoothing: sharp edges and no gaps at any scale.
            Image(decorative: image, scale: 1).resizable().interpolation(.none)
        }
    }
}

/// One frame of the scene. Depends on nothing but the tick.
struct MascotFrame {
    static let width = 66
    static let height = 38
    private static let side = 32

    private enum Palette {
        static let outline: UInt32 = 0x07080c
        static let shadow: UInt32 = 0x0b0b12
        static let hood: UInt32 = 0x23262f
        static let highlight: UInt32 = 0x444a58
        static let eye: UInt32 = 0xffffff
        static let backdrop: UInt32 = 0x071a11
        // From the tail of a drop to its head.
        static let codeInHood: [UInt32] = [0x14512f, 0x2fae6c, 0xd8ffe9]
        static let codeBehind: [UInt32] = [0x0e3622, 0x175c39, 0x3fae7a]
    }

    /// Colours as 0xRRGGBB, row by row from the top.
    let pixels: [UInt32]

    init(tick: Int) {
        var scene = [UInt32](repeating: Palette.backdrop, count: Self.width * Self.height)
        for x in stride(from: 1, to: Self.width, by: 2) {
            for y in 0..<Self.height {
                if let level = Self.rain(column: x + 40, row: y, tick: tick, period: 23) {
                    scene[y * Self.width + x] = Palette.codeBehind[level]
                }
            }
        }
        // The mascot stands in the middle of the bottom edge.
        let left = (Self.width - Self.side) / 2, top = Self.height - Self.side
        for (index, color) in Self.face(tick: tick).enumerated() {
            guard let color else { continue }
            scene[(top + index / Self.side) * Self.width + left + index % Self.side] = color
        }
        pixels = scene
    }

    /// The same pseudo-random number in 0..<1 for the same column every time.
    private static func random(_ seed: Int) -> Double {
        abs(sin(Double(seed) * 127.1 + 311.7) * 43758).truncatingRemainder(dividingBy: 1)
    }

    /// Brightness of the falling code in a cell, 0 to 2, or nil where there is none.
    private static func rain(column: Int, row: Int, tick: Int, period: Int) -> Int? {
        let shifted = (row - tick / 2 - Int(random(column) * Double(period))) % period
        let position = (shifted + period) % period
        if position == period - 1 { return 2 }
        if position > period - 4 { return 1 }
        return position > period - 7 ? 0 : nil
    }

    /// The mascot alone, 32 by 32; nil is transparent.
    private static func face(tick: Int) -> [UInt32?] {
        var grid = [UInt32?](repeating: nil, count: side * side)
        for y in 0..<side {
            for x in 0..<side {
                let dx = Double(x) - 15.5, dy = Double(y) - 15
                let hood = pow(dx / 13.5, 2) + pow(dy / 14.5, 2)
                let opening = pow(dx / 8.6, 2) + pow(dy / 9, 2)
                let isShoulder = y > 20 && abs(dx) < 9 + Double(y - 20) * 0.8
                if opening < 0.9 {
                    grid[y * side + x] = Palette.shadow
                } else if opening < 1.25 {
                    grid[y * side + x] = Palette.outline
                } else if hood < 1 || isShoulder {
                    grid[y * side + x] = Palette.hood
                }
            }
        }

        let shape = grid
        for index in shape.indices where shape[index] != nil {
            let x = index % side
            if index < side || shape[index - side] == nil
                || (x > 0 && shape[index - 1] == nil) || (x < side - 1 && shape[index + 1] == nil) {
                grid[index] = Palette.outline
            }
        }

        // Light falls from the upper left.
        let outlined = grid
        for index in side..<outlined.count
        where outlined[index] == Palette.hood && outlined[index - side] == Palette.outline && index % side < 22 {
            grid[index] = Palette.highlight
        }

        for x in stride(from: 8, to: 24, by: 2) {
            for y in 6..<24 where grid[y * side + x] == Palette.shadow {
                if let level = rain(column: x, row: y, tick: tick, period: 9) {
                    grid[y * side + x] = Palette.codeInHood[level]
                }
            }
        }

        let isBlinking = tick % 26 > 23
        for left in [10, 18] {
            for y in (isBlinking ? 15 : 13)..<16 {
                for x in left..<left + 4 { grid[y * side + x] = Palette.eye }
            }
        }
        return grid
    }

    /// The frame with one pixel per cell.
    var image: CGImage? {
        let bytes = pixels.flatMap { color -> [UInt8] in
            [UInt8(color >> 16 & 0xff), UInt8(color >> 8 & 0xff), UInt8(color & 0xff), 0xff]
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: Self.width, height: Self.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Tells whether any part of the window can be seen: false once it is closed, hidden or fully covered.
private struct WindowVisibility: NSViewRepresentable {
    @Binding var isOnScreen: Bool

    final class Sensor: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let name = NSWindow.didChangeOcclusionStateNotification
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(report), name: name, object: window)
            }
            // Not in the middle of a view update.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        @objc private func report() { onChange(window?.occlusionState.contains(.visible) == true) }
    }

    func makeNSView(context: Context) -> Sensor { Sensor() }
    func updateNSView(_ view: Sensor, context: Context) { view.onChange = { isOnScreen = $0 } }
}

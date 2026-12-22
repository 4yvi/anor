#!/usr/bin/env swift
// Draws the app icon from code, so that it needs no third-party artwork.
// Usage: swift scripts/make-icon.swift   (writes Resources/AppIcon.icns and docs/icon.png)
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

func fill(_ context: CGContext, _ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray,
                              locations: nil)!
    context.saveGState()
    context.addPath(path)
    context.clip()
    context.drawLinearGradient(gradient, start: from, end: to,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

/// Draws on a 1024 point canvas, origin at the bottom left.
func draw(_ context: CGContext) {
    // The body follows the macOS grid: 824 points with a margin for the shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.45))
    context.addPath(shape)
    context.setFillColor(color(0x101317))
    context.fillPath()
    context.restoreGState()
    fill(context, shape, [color(0x23262d), color(0x0b1a20)], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))

    // A soft glow behind the stack.
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: [color(0x1fc8e0, 0.30), color(0x1fc8e0, 0)] as CFArray, locations: nil)!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 512), startRadius: 0,
                               endCenter: CGPoint(x: 512, y: 512), endRadius: 430, options: [])
    context.restoreGState()

    // Thin light edge, as on glass.
    context.addPath(CGPath(roundedRect: body.insetBy(dx: 3, dy: 3), cornerWidth: 183, cornerHeight: 183, transform: nil))
    context.setStrokeColor(color(0xffffff, 0.13))
    context.setLineWidth(6)
    context.strokePath()

    let half: CGFloat = 250      // half width of a disk
    let rise: CGFloat = 84       // half height of its elliptic faces
    let depth: CGFloat = 104     // thickness of its side
    let tops: [CGFloat] = [414, 562, 710]   // bottom disk first, so that upper ones cover it
    for (index, top) in tops.enumerated() {
        let face = CGRect(x: 512 - half, y: top - rise, width: half * 2, height: rise * 2)
        let side = CGMutablePath()
        side.move(to: CGPoint(x: 512 - half, y: top))
        side.addLine(to: CGPoint(x: 512 - half, y: top - depth))
        side.addCurve(to: CGPoint(x: 512, y: top - depth - rise),
                      control1: CGPoint(x: 512 - half, y: top - depth - rise * 0.552),
                      control2: CGPoint(x: 512 - half * 0.552, y: top - depth - rise))
        side.addCurve(to: CGPoint(x: 512 + half, y: top - depth),
                      control1: CGPoint(x: 512 + half * 0.552, y: top - depth - rise),
                      control2: CGPoint(x: 512 + half, y: top - depth - rise * 0.552))
        side.addLine(to: CGPoint(x: 512 + half, y: top))
        side.closeSubpath()

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -16), blur: 30, color: color(0x000000, 0.55))
        context.addPath(side)
        context.setFillColor(color(0x0d5a7a))
        context.fillPath()
        context.restoreGState()

        let bright = CGFloat(index) * 0.06
        fill(context, side, [color(0x1b8fc4, 0.95), color(0x5fe3ea, 0.95), color(0x1570a8, 0.95)],
             from: CGPoint(x: 512 - half, y: top), to: CGPoint(x: 512 + half, y: top - depth))
        let lid = CGPath(ellipseIn: face, transform: nil)
        fill(context, lid, [color(0xd9fbff), color(0x4fd2e6), color(0x2a9fce)],
             from: CGPoint(x: 512 - half * 0.7, y: top + rise), to: CGPoint(x: 512 + half * 0.5, y: top - rise))
        context.addPath(lid)
        context.setStrokeColor(color(0xffffff, 0.45 + bright))
        context.setLineWidth(5)
        context.strokePath()
    }
}

func png(_ size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    draw(context)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try png(points).write(to: set.appendingPathComponent("icon_\(points)x\(points).png"))
    try png(points * 2).write(to: set.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", set.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try iconutil.run()
iconutil.waitUntilExit()
try png(256).write(to: root.appendingPathComponent("docs/icon.png"))
try FileManager.default.removeItem(at: set)
print("Wrote Resources/AppIcon.icns, exit \(iconutil.terminationStatus)")

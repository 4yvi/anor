#!/usr/bin/env swift
// Draws the app icon from code, so that it needs no third-party artwork.
// Usage: swift scripts/make-icon.swift [--black]   (writes Resources/AppIcon.icns and docs/icon.png)
// The default background is a colour gradient; `--black` puts the same glass on black.
import AppKit
import CoreImage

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

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let isBlack = CommandLine.arguments.contains("--black")
let imaging = CIContext(options: [.workingColorSpace: space, .outputColorSpace: space])

func glow(_ context: CGContext, _ center: CGPoint, _ radius: CGFloat, _ hex: UInt32, _ alpha: CGFloat) {
    let gradient = CGGradient(colorsSpace: space, colors: [color(hex, alpha), color(hex, 0)] as CFArray,
                              locations: nil)!
    context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                               endRadius: radius, options: [])
}

/// A solid ball of colour, there to be seen through the glass.
func orb(_ context: CGContext, _ center: CGPoint, _ radius: CGFloat, _ colors: [CGColor]) {
    let path = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                        width: radius * 2, height: radius * 2), transform: nil)
    fill(context, path, colors, from: CGPoint(x: center.x - radius, y: center.y + radius),
         to: CGPoint(x: center.x + radius, y: center.y - radius))
}

/// Everything drawn so far, frosted.
func blurred(_ context: CGContext, radius: CGFloat) -> CGImage {
    let image = CIImage(cgImage: context.makeImage()!)
    let soft = image.clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius * CGFloat(context.width) / 1024])
        .applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.35, "inputBrightness": 0.02])
    return imaging.createCGImage(soft, from: image.extent)!
}

/// A pane of frosted glass in the shape of `path`.
func glass(_ context: CGContext, _ path: CGPath, tint: CGFloat) {
    let box = path.boundingBox
    let behind = blurred(context, radius: 26)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: color(0x000000, 0.6))
    context.addPath(path)
    context.setFillColor(color(0x000000))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(path)
    context.clip()
    context.draw(behind, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
    context.restoreGState()

    // Milkiness, brightest towards the light.
    fill(context, path, [color(0xffffff, tint + 0.16), color(0xffffff, tint), color(0xffffff, tint * 0.4)],
         from: CGPoint(x: box.minX, y: box.maxY), to: CGPoint(x: box.maxX, y: box.minY))

    // The edge catches light at the top left and bottom right.
    context.saveGState()
    context.addPath(path)
    context.setLineWidth(5)
    context.replacePathWithStrokedPath()
    context.clip()
    let edge = CGGradient(colorsSpace: space, colors: [color(0xffffff, 0.95), color(0xffffff, 0.14),
                                                        color(0xffffff, 0.55)] as CFArray, locations: [0, 0.55, 1])!
    context.drawLinearGradient(edge, start: CGPoint(x: box.minX, y: box.maxY),
                               end: CGPoint(x: box.maxX, y: box.minY), options: [])
    context.restoreGState()
}

/// Draws on a 1024 point canvas, origin at the bottom left.
func draw(_ context: CGContext) {
    // The body follows the macOS grid: 824 points with a margin around it.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.addPath(shape)
    context.clip()
    if isBlack {
        context.setFillColor(color(0x000000))
        context.fill(body)
        glow(context, CGPoint(x: 330, y: 700), 330, 0x00d5ff, 0.45)
        glow(context, CGPoint(x: 720, y: 330), 350, 0x7b4dff, 0.50)
    } else {
        fill(context, shape, [color(0x2fd4e8), color(0x4a63f0), color(0x8a35d6)],
             from: CGPoint(x: 160, y: 900), to: CGPoint(x: 864, y: 124))
        glow(context, CGPoint(x: 210, y: 210), 420, 0x14e0c0, 0.55)
        glow(context, CGPoint(x: 830, y: 800), 400, 0xff6fb5, 0.65)
    }
    orb(context, CGPoint(x: 310, y: 690), 132, isBlack ? [color(0x6ff6ff), color(0x0090e0)]
        : [color(0xffd86b), color(0xff5fa2)])
    orb(context, CGPoint(x: 728, y: 318), 150, isBlack ? [color(0xc084ff), color(0x3b2bd6)]
        : [color(0x7ff5ff), color(0x2a6bff)])

    let half: CGFloat = 244      // half width of a disk
    let rise: CGFloat = 76       // half height of its elliptic faces
    let depth: CGFloat = 92      // thickness of its side
    for top in [398, 546, 694] as [CGFloat] {   // bottom disk first: each one frosts what is under it
        let slab = CGMutablePath()
        slab.move(to: CGPoint(x: 512 - half, y: top))
        slab.addCurve(to: CGPoint(x: 512, y: top + rise),
                      control1: CGPoint(x: 512 - half, y: top + rise * 0.552),
                      control2: CGPoint(x: 512 - half * 0.552, y: top + rise))
        slab.addCurve(to: CGPoint(x: 512 + half, y: top),
                      control1: CGPoint(x: 512 + half * 0.552, y: top + rise),
                      control2: CGPoint(x: 512 + half, y: top + rise * 0.552))
        slab.addLine(to: CGPoint(x: 512 + half, y: top - depth))
        slab.addCurve(to: CGPoint(x: 512, y: top - depth - rise),
                      control1: CGPoint(x: 512 + half, y: top - depth - rise * 0.552),
                      control2: CGPoint(x: 512 + half * 0.552, y: top - depth - rise))
        slab.addCurve(to: CGPoint(x: 512 - half, y: top - depth),
                      control1: CGPoint(x: 512 - half * 0.552, y: top - depth - rise),
                      control2: CGPoint(x: 512 - half, y: top - depth - rise * 0.552))
        slab.closeSubpath()
        glass(context, slab, tint: isBlack ? 0.09 : 0.16)

        // The front rim of the top face.
        let lid = CGPath(ellipseIn: CGRect(x: 512 - half, y: top - rise, width: half * 2, height: rise * 2),
                         transform: nil)
        fill(context, lid, [color(0xffffff, 0.30), color(0xffffff, 0.02)],
             from: CGPoint(x: 512 - half * 0.7, y: top + rise), to: CGPoint(x: 512 + half * 0.6, y: top - rise))
        context.addPath(lid)
        context.setStrokeColor(color(0xffffff, 0.42))
        context.setLineWidth(4)
        context.strokePath()
    }
    context.restoreGState()

    // Thin light edge of the body, so that black does not vanish on a dark desktop.
    context.addPath(CGPath(roundedRect: body.insetBy(dx: 2, dy: 2), cornerWidth: 184, cornerHeight: 184, transform: nil))
    context.setStrokeColor(color(0xffffff, 0.16))
    context.setLineWidth(4)
    context.strokePath()
}

func png(_ size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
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

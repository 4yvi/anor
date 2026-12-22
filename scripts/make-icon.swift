#!/usr/bin/env swift
// Draws the app icon from code, so that it needs no third-party artwork.
// Usage: swift scripts/make-icon.swift   (writes Resources/AppIcon.icns and docs/icon.png)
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

typealias P = CGPoint
func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}
func circle(_ c: P, _ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil) }
func softPolygon(_ points: [P], _ r: CGFloat) -> CGPath {
    let p = CGMutablePath(), n = points.count
    p.move(to: P(x: (points[n - 1].x + points[0].x) / 2, y: (points[n - 1].y + points[0].y) / 2))
    for i in 0..<n { p.addArc(tangent1End: points[i], tangent2End: points[(i + 1) % n], radius: r) }
    p.closeSubpath(); return p
}
let cyan = [color(0x6ff6ff), color(0x0090e0)], violet = [color(0xc084ff), color(0x3b2bd6)]
let pink = [color(0xff8ac4), color(0xc0267a)]
func stroke(_ context: CGContext, _ path: CGPath, _ width: CGFloat, _ alpha: CGFloat = 0.92, _ hex: UInt32 = 0xffffff) {
    context.addPath(path); context.setStrokeColor(color(hex, alpha)); context.setLineWidth(width)
    context.setLineCap(.round); context.setLineJoin(.round); context.strokePath()
}

/// A cube of glass panes with light inside and behind it.
func motif(_ c: CGContext) {
    orb(c, P(x: 512, y: 500), 150, violet); orb(c, P(x: 350, y: 680), 90, cyan); orb(c, P(x: 700, y: 330), 90, pink)
    let t = P(x: 512, y: 770), tl = P(x: 290, y: 642), tr = P(x: 734, y: 642), m = P(x: 512, y: 514)
    let bl = P(x: 290, y: 382), br = P(x: 734, y: 382), bt = P(x: 512, y: 254)
    glass(c, softPolygon([tl, m, bt, bl], 26), tint: 0.05); glass(c, softPolygon([m, tr, br, bt], 26), tint: 0.09)
    glass(c, softPolygon([t, tr, m, tl], 26), tint: 0.18)
}

func render() -> CGImage {
    let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let body = rounded(100, 100, 824, 824, 186)
    context.saveGState(); context.addPath(body); context.clip()
    context.setFillColor(color(0x000000)); context.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    glow(context, P(x: 330, y: 700), 330, 0x00d5ff, 0.30); glow(context, P(x: 720, y: 330), 350, 0x7b4dff, 0.34)
    motif(context)
    context.restoreGState()
    stroke(context, rounded(102, 102, 820, 820, 184), 4, 0.16)
    return context.makeImage()!
}

/// Writes an .icns with every size macOS asks for, downscaled from the 1024 point drawing.
func writeIcns(_ image: CGImage, to url: URL) throws {
    let set = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        try png(image, points).write(to: set.appendingPathComponent("icon_\(points)x\(points).png"))
        try png(image, points * 2).write(to: set.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", set.path, "-o", url.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    try FileManager.default.removeItem(at: set)
    guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

func png(_ image: CGImage, _ size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let image = render()
try writeIcns(image, to: root.appendingPathComponent("Resources/AppIcon.icns"))
try png(image, 256).write(to: root.appendingPathComponent("docs/icon.png"))
print("Wrote Resources/AppIcon.icns and docs/icon.png")

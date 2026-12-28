import CoreGraphics
import Foundation
import ImageIO

let iconset = URL(fileURLWithPath: CommandLine.arguments[1])
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let blue = CGGradient(
    colorSpace: rgb,
    colorComponents: [
        0.15, 0.78, 1.00, 1,
        0.02, 0.49, 0.99, 1,
        0.13, 0.25, 0.84, 1,
    ], locations: nil, count: 3)!

// Centered on a 1024 pt canvas, leaving the standard macOS icon inset.
let tile = CGMutablePath()
tile.move(to: CGPoint(x: -150, y: -412))
for side in 0..<4 {
    let turn = CGAffineTransform(rotationAngle: CGFloat(side) * .pi / 2)
    tile.addLine(to: CGPoint(x: 150, y: -412), transform: turn)
    tile.addCurve(
        to: CGPoint(x: 358, y: -358), control1: CGPoint(x: 260, y: -412),
        control2: CGPoint(x: 316, y: -400), transform: turn)
    tile.addCurve(
        to: CGPoint(x: 412, y: -150), control1: CGPoint(x: 400, y: -316),
        control2: CGPoint(x: 412, y: -260), transform: turn)
}
tile.closeSubpath()

let render = { (size: Int) -> CGImage in
    let c = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    c.scaleBy(x: scale, y: scale)
    c.translateBy(x: 512, y: 512)
    c.saveGState()
    c.setShadow(
        offset: CGSize(width: 0, height: -16 * scale), blur: 30 * scale,
        color: CGColor(gray: 0, alpha: 0.25))
    c.setFillColor(red: 0.04, green: 0.5, blue: 0.95, alpha: 1)
    c.addPath(tile)
    c.fillPath()
    c.restoreGState()

    c.addPath(tile)
    c.clip()
    c.drawLinearGradient(
        blue, start: CGPoint(x: -180, y: 436), end: CGPoint(x: 180, y: -436),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.setStrokeColor(gray: 1, alpha: 0.2)
    c.setLineWidth(8)
    c.addPath(tile)
    c.strokePath()

    c.setShadow(
        offset: CGSize(width: 0, height: -8 * scale), blur: 14 * scale,
        color: CGColor(srgbRed: 0, green: 0.13, blue: 0.55, alpha: 0.28))
    c.setStrokeColor(gray: 1, alpha: 1)
    c.setLineCap(.round)
    c.setLineJoin(.round)
    c.setLineWidth(84)
    for _ in 0..<2 {
        c.move(to: CGPoint(x: -240, y: 32))
        c.addCurve(
            to: CGPoint(x: -132, y: 136), control1: CGPoint(x: -240, y: 96),
            control2: CGPoint(x: -196, y: 136))
        c.addLine(to: CGPoint(x: 220, y: 136))
        c.move(to: CGPoint(x: 112, y: 244))
        c.addLine(to: CGPoint(x: 220, y: 136))
        c.addLine(to: CGPoint(x: 112, y: 28))
        c.strokePath()
        c.rotate(by: .pi)
    }
    return c.makeImage()!
}

try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let file = iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let png = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, render(size * scale), nil)
        precondition(CGImageDestinationFinalize(png), "Cannot write \(file.path)")
    }
}

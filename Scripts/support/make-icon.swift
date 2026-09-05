// Renders AIRobot's app icon into an .iconset, for iconutil to package into AppIcon.icns.
//
// Drawn in code rather than shipped as a binary asset so it is reproducible and reviewable: a
// friendly robot head on a rounded slate, which reads at 16pt and at 1024pt alike.
import AppKit

let arguments = CommandLine.arguments
let outputDir = arguments.count > 1 ? arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

func draw(size: Int) -> NSBitmapImageRep {
    let dimension = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    let scale = dimension / 1024.0
    func s(_ v: CGFloat) -> CGFloat { v * scale }

    // Rounded-rect background with a vertical gradient — a macOS-y "squircle" inset a little.
    let inset = s(64)
    let rect = CGRect(x: inset, y: inset, width: dimension - inset * 2, height: dimension - inset * 2)
    let corner = s(200)
    let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.addPath(path)
    ctx.clip()
    let colorspace = CGColorSpaceCreateDeviceRGB()
    let gradient = CGGradient(colorsSpace: colorspace, colors: [
        CGColor(red: 0.22, green: 0.30, blue: 0.46, alpha: 1),
        CGColor(red: 0.10, green: 0.14, blue: 0.24, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: dimension), end: CGPoint(x: 0, y: 0), options: [])
    ctx.resetClip()

    // Antenna.
    ctx.setStrokeColor(CGColor(red: 0.55, green: 0.75, blue: 0.95, alpha: 1))
    ctx.setLineWidth(s(26))
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: dimension / 2, y: s(760)))
    ctx.addLine(to: CGPoint(x: dimension / 2, y: s(830)))
    ctx.strokePath()
    ctx.setFillColor(CGColor(red: 0.45, green: 0.85, blue: 0.65, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: dimension / 2 - s(34), y: s(824), width: s(68), height: s(68)))

    // Robot head — a rounded slab.
    let head = CGRect(x: s(300), y: s(300), width: s(424), height: s(400))
    let headPath = CGPath(roundedRect: head, cornerWidth: s(90), cornerHeight: s(90), transform: nil)
    ctx.addPath(headPath)
    ctx.setFillColor(CGColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1))
    ctx.fillPath()

    // Eyes — two friendly cyan discs.
    ctx.setFillColor(CGColor(red: 0.16, green: 0.55, blue: 0.75, alpha: 1))
    let eyeY = s(500)
    let eyeR = s(58)
    for eyeX in [s(410), s(614)] {
        ctx.fillEllipse(in: CGRect(x: eyeX - eyeR, y: eyeY - eyeR, width: eyeR * 2, height: eyeR * 2))
        // A small highlight.
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
        ctx.fillEllipse(in: CGRect(x: eyeX - eyeR + s(14), y: eyeY + s(6), width: s(24), height: s(24)))
        ctx.setFillColor(CGColor(red: 0.16, green: 0.55, blue: 0.75, alpha: 1))
    }

    // Mouth — a calm rounded bar.
    let mouth = CGRect(x: s(410), y: s(380), width: s(204), height: s(34))
    ctx.addPath(CGPath(roundedRect: mouth, cornerWidth: s(17), cornerHeight: s(17), transform: nil))
    ctx.setFillColor(CGColor(red: 0.55, green: 0.62, blue: 0.72, alpha: 1))
    ctx.fillPath()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// The ten entries iconutil expects.
let sizes: [(name: String, px: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for (name, px) in sizes {
    let rep = draw(size: px)
    guard let data = rep.representation(using: .png, properties: [:]) else { continue }
    try? data.write(to: URL(fileURLWithPath: "\(outputDir)/\(name).png"))
}
print("wrote \(outputDir)")

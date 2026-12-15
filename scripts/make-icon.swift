// Draws the app icon and packs it into Resources/AppIcon.icns.
//
//     swift scripts/make-icon.swift [--iconset DIR] [OUTPUT.icns]
//
// Needs only Command Line Tools: AppKit/CoreGraphics draw every size of the .iconset from
// scratch (so the small sizes are drawn for their pixel grid, not shrunk from 1024), then
// `iconutil` packs them. Pass --iconset to keep the PNGs (to look at them); otherwise they go
// to a temporary directory that is removed afterwards.
//
// The motif is the app's own identity: a row of status dots (working, waiting, needs you,
// ended) on a dark glass tile, laid out on the macOS icon grid (an 824 pt body on a 1024 pt
// canvas, room for the shadow).

import AppKit

// MARK: - Arguments

var iconsetArgument: String?
/// Defaults to the repository's Resources/AppIcon.icns wherever the script is run from.
var outputArgument = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/AppIcon.icns").path
var arguments = Array(CommandLine.arguments.dropFirst())
while let argument = arguments.first {
    arguments.removeFirst()
    if argument == "--iconset", let dir = arguments.first {
        arguments.removeFirst()
        iconsetArgument = dir
    } else if argument.hasPrefix("-") {
        FileHandle.standardError.write(Data("usage: swift scripts/make-icon.swift [--iconset DIR] [OUTPUT.icns]\n".utf8))
        exit(2)
    } else {
        outputArgument = argument
    }
}

// MARK: - Palette

/// sRGB colour from 0–255 components, so the values read like the design tokens they are.
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

/// Blends `color` toward `other` by `t` (0 = color, 1 = other), keeping the alpha of `color`.
func mix(_ color: CGColor, _ other: CGColor, _ t: CGFloat) -> CGColor {
    let a = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!.components!
    let b = other.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!.components!
    return CGColor(srgbRed: a[0] + (b[0] - a[0]) * t, green: a[1] + (b[1] - a[1]) * t,
                   blue: a[2] + (b[2] - a[2]) * t, alpha: a[3])
}

let white = rgb(255, 255, 255)
let black = rgb(0, 0, 0)
/// The same system colours the panel's dots use, so the icon and the app agree.
let green = rgb(52, 199, 89)
let yellow = rgb(255, 204, 0)
let red = rgb(255, 69, 58)
let gray = rgb(142, 142, 147)

// MARK: - Geometry

/// The macOS icon body: a rounded square with "continuous" corners, where the curvature eases
/// into the straight edges instead of jumping (a plain rounded rect looks pinched next to the
/// system's icons). The control points are the well-known fit of Apple's own curve, in units
/// of the corner radius, measured from the corner along the edge it comes from (u) and the edge
/// it leaves on (v).
func continuousRoundedSquare(_ rect: CGRect, radius r: CGFloat) -> CGPath {
    typealias Corner = (point: CGPoint, back: CGVector, forward: CGVector)
    // Clockwise in y-up space, starting at the top-right corner.
    let corners: [Corner] = [
        (CGPoint(x: rect.maxX, y: rect.maxY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1)),
        (CGPoint(x: rect.maxX, y: rect.minY), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0)),
        (CGPoint(x: rect.minX, y: rect.minY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1)),
        (CGPoint(x: rect.minX, y: rect.maxY), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0)),
    ]
    let path = CGMutablePath()
    for (index, corner) in corners.enumerated() {
        func p(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(x: corner.point.x + (u * corner.back.dx + v * corner.forward.dx) * r,
                    y: corner.point.y + (u * corner.back.dy + v * corner.forward.dy) * r)
        }
        if index == 0 { path.move(to: p(1.52866483, 0)) } else { path.addLine(to: p(1.52866483, 0)) }
        path.addCurve(to: p(0.66993427, 0.06549600), control1: p(1.08849323, 0), control2: p(0.86840689, 0))
        path.addLine(to: p(0.63149399, 0.07491100))
        path.addCurve(to: p(0.07491176, 0.63149399), control1: p(0.37282392, 0.16905899), control2: p(0.16906013, 0.37282401))
        path.addCurve(to: p(0, 1.52866483), control1: p(0, 0.86840701), control2: p(0, 1.08849299))
    }
    path.closeSubpath()
    return path
}

func linearGradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)!
}

// MARK: - Drawing

/// Draws the icon into `ctx`, whose user space is the 1024 pt design canvas (y up).
/// `pixels` is the real output size: below 64 px the glass bar and the fourth dot would be
/// mush, so the small sizes get three bigger dots and thicker strokes instead.
func drawIcon(in ctx: CGContext, pixels: Int) {
    let small = pixels < 64
    /// One device pixel in design units, so hairlines stay at least a pixel wide.
    let px = 1024 / CGFloat(pixels)
    /// Core Graphics takes shadow offset and blur in device pixels, ignoring the scale of the
    /// context, so they are converted from design units here.
    func setShadow(dy: CGFloat, blur: CGFloat, color: CGColor) {
        ctx.setShadow(offset: CGSize(width: 0, height: dy / px), blur: blur / px, color: color)
    }

    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = continuousRoundedSquare(body, radius: 185.4)

    // Drop shadow under the tile, as on the system's own icons.
    ctx.saveGState()
    setShadow(dy: -10, blur: 24, color: rgb(0, 0, 0, 0.45))
    ctx.addPath(bodyPath)
    ctx.setFillColor(rgb(20, 22, 28))
    ctx.fillPath()
    ctx.restoreGState()

    // The tile: deep graphite with a slight blue cast, lighter at the top like lit glass.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.drawLinearGradient(linearGradient([rgb(64, 70, 86), rgb(30, 33, 42), rgb(14, 15, 20)], [0, 0.5, 1]),
                           start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    // A broad soft glow from above.
    ctx.drawRadialGradient(linearGradient([rgb(255, 255, 255, 0.16), rgb(255, 255, 255, 0)], [0, 1]),
                           startCenter: CGPoint(x: 512, y: 980), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 980), endRadius: 620, options: [])
    // Specular sheen: a curved band across the top third, the classic glass highlight.
    let sheen = CGMutablePath()
    sheen.move(to: CGPoint(x: body.minX, y: body.maxY))
    sheen.addLine(to: CGPoint(x: body.minX, y: 700))
    sheen.addQuadCurve(to: CGPoint(x: body.maxX, y: 640), control: CGPoint(x: 520, y: 560))
    sheen.addLine(to: CGPoint(x: body.maxX, y: body.maxY))
    sheen.closeSubpath()
    ctx.addPath(sheen)
    ctx.clip()
    ctx.drawLinearGradient(linearGradient([rgb(255, 255, 255, 0.12), rgb(255, 255, 255, 0.015)], [0, 1]),
                           start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: 600), options: [])
    ctx.restoreGState()

    // Rim light: brightest at the top left where the light comes from, as glass catches it,
    // with a weaker bounce at the bottom right.
    ctx.saveGState()
    let rimWidth = max(small ? 2 * px : 1.2 * px, 5)
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.addPath(bodyPath)
    ctx.setLineWidth(rimWidth * 2) // half of it falls outside the clip
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(linearGradient([rgb(255, 255, 255, 0.60), rgb(255, 255, 255, 0.07), rgb(255, 255, 255, 0.22)],
                                          [0, 0.55, 1]),
                           start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    ctx.restoreGState()

    // The dots, centred a touch below the middle so the sheen has room above them.
    let colors = small ? [green, yellow, red] : [green, yellow, red, gray]
    /// Lit states glow; "ended" (gray) is unlit, as in the app.
    let glows = small ? [true, true, true] : [true, true, true, false]
    let diameter: CGFloat = small ? 184 : 124
    let gap: CGFloat = small ? 80 : 44
    let rowWidth = CGFloat(colors.count) * diameter + CGFloat(colors.count - 1) * gap
    let centerY: CGFloat = small ? 500 : 486

    if !small {
        // A glass bar holding the dots: the app's panel, reduced to one row.
        let padding: CGFloat = 50
        let bar = CGRect(x: 512 - rowWidth / 2 - padding, y: centerY - diameter / 2 - padding,
                         width: rowWidth + 2 * padding, height: diameter + 2 * padding)
        let barPath = CGPath(roundedRect: bar, cornerWidth: bar.height / 2, cornerHeight: bar.height / 2, transform: nil)
        ctx.saveGState()
        setShadow(dy: -8, blur: 30, color: rgb(0, 0, 0, 0.5))
        ctx.addPath(barPath)
        ctx.setFillColor(rgb(8, 9, 12, 0.55))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(barPath)
        ctx.clip()
        ctx.drawLinearGradient(linearGradient([rgb(255, 255, 255, 0.14), rgb(255, 255, 255, 0.03), rgb(255, 255, 255, 0.06)],
                                              [0, 0.55, 1]),
                               start: CGPoint(x: 0, y: bar.maxY), end: CGPoint(x: 0, y: bar.minY), options: [])
        // Its rim, brighter on top.
        ctx.addPath(barPath)
        ctx.setLineWidth(max(1.2 * px, 4) * 2)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(linearGradient([rgb(255, 255, 255, 0.45), rgb(255, 255, 255, 0.06), rgb(255, 255, 255, 0.16)],
                                              [0, 0.55, 1]),
                               start: CGPoint(x: 0, y: bar.maxY), end: CGPoint(x: 0, y: bar.minY), options: [])
        ctx.restoreGState()
    }

    for (index, color) in colors.enumerated() {
        let x = 512 - rowWidth / 2 + CGFloat(index) * (diameter + gap)
        let dot = CGRect(x: x, y: centerY - diameter / 2, width: diameter, height: diameter)
        let center = CGPoint(x: dot.midX, y: dot.midY)
        let radius = diameter / 2

        // Glow: a lit dot lights the glass around it.
        ctx.saveGState()
        setShadow(dy: 0, blur: small ? 30 : 46, color: color.copy(alpha: glows[index] ? 0.75 : 0.15)!)
        ctx.addEllipse(in: dot)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()

        // Body: lit from above, so lighter at the top and deeper at the bottom.
        ctx.saveGState()
        ctx.addEllipse(in: dot)
        ctx.clip()
        ctx.drawRadialGradient(linearGradient([mix(color, white, 0.30), color, mix(color, black, 0.28)], [0, 0.55, 1]),
                               startCenter: CGPoint(x: center.x, y: center.y + radius * 0.45), startRadius: 0,
                               endCenter: center, endRadius: radius * 1.05, options: [.drawsAfterEndLocation])
        // Specular cap on the upper half.
        if !small {
            let cap = CGRect(x: center.x - radius * 0.62, y: center.y + radius * 0.12,
                             width: radius * 1.24, height: radius * 0.78)
            ctx.addEllipse(in: cap)
            ctx.clip()
            ctx.drawLinearGradient(linearGradient([rgb(255, 255, 255, 0.62), rgb(255, 255, 255, 0.0)], [0, 1]),
                                   start: CGPoint(x: 0, y: cap.maxY), end: CGPoint(x: 0, y: cap.minY), options: [])
        }
        ctx.restoreGState()
    }
}

/// Renders one square PNG of `pixels` × `pixels`.
func png(pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    drawIcon(in: ctx, pixels: pixels)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

// MARK: - Output

let fileManager = FileManager.default
let iconset: URL
if let iconsetArgument {
    iconset = URL(fileURLWithPath: iconsetArgument)
} else {
    iconset = fileManager.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
}
try? fileManager.removeItem(at: iconset)
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)

/// iconutil's naming: every point size at 1x and 2x.
for points in [16, 32, 128, 256, 512] {
    try png(pixels: points).write(to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try png(pixels: points * 2).write(to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", outputArgument]
try iconutil.run()
iconutil.waitUntilExit()
if iconsetArgument == nil { try? fileManager.removeItem(at: iconset) }
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed (\(iconutil.terminationStatus))\n".utf8))
    exit(1)
}
print("wrote \(outputArgument)")

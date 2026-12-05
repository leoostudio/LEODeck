import AppKit

private let width = 900
private let height = 540
private let iconSize = 72
private let appX = 264
private let applicationsX = 567
private let iconY = 207
private let backgroundShade: UInt32 = 0xF2F7FA

private func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: x, y: CGFloat(height) - y - h, width: w, height: h)
}

private func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
    NSPoint(x: x, y: CGFloat(height) - y)
}

private func fill(_ frame: NSRect, with shade: UInt32) {
    color(shade).setFill()
    frame.fill()
}

private func text(_ value: String, in frame: NSRect, font: NSFont, color: NSColor,
                  alignment: NSTextAlignment = .left, tracking: CGFloat = 0) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    (value as NSString).draw(in: frame, withAttributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: paragraph, .kern: tracking
    ])
}

private func drawBadge(_ title: String, in frame: NSRect, font: NSFont) {
    let shape = NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2)
    color(0xFCFDFD).setFill()
    shape.fill()
    color(0xDCE3E7).setStroke()
    shape.lineWidth = 1
    shape.stroke()
    text(title, in: frame.insetBy(dx: 4, dy: 6), font: font, color: color(0x27333D), alignment: .center)
}

private func drawIconCard(centerX: Int) {
    let frame = rect(CGFloat(centerX - 62), 160, 124, 110)
    let card = NSBezierPath(roundedRect: frame, xRadius: 15, yRadius: 15)
    color(0xFEFFFF).withAlphaComponent(0.91).setFill()
    card.fill()
    color(0xBECDD7).withAlphaComponent(0.82).setStroke()
    card.lineWidth = 0.75
    card.stroke()
}

private struct Wave {
    let path: CGPath
    let tint: NSColor
    let opacity: CGFloat
    let lineWidth: CGFloat
}

private let fadeStops: [CGFloat] = [0, 0.07, 0.25, 0.74, 0.93, 1]
private let edgeStrength: [CGFloat] = [0.81, 0.91, 1, 1, 0.91, 0.81]

private func makeWaves() -> [Wave] {
    let lineCount = 28
    let curveCount = 48
    let step = 1 / CGFloat(curveCount)
    let derivativeStep: CGFloat = 0.0001
    let paleBlue = color(0x80B1D5)
    let seaBlue = color(0x259FC4)
    let paleTurquoise = color(0x63CED1)

    return (0..<lineCount).map { index in
        let level = CGFloat(index) / CGFloat(lineCount - 1)
        let offset = level - 0.5
        let phase = CGFloat(index) * 0.225 + 0.55
        let strength = cos(offset * .pi * 0.72)
        let amplitude = 55 * (0.36 + 0.64 * strength)

        func waveY(at progress: CGFloat) -> CGFloat {
            let primary = sin(2 * .pi * 1.77 * progress + phase)
            let secondary = sin(2 * .pi * 3.72 * progress - phase * 0.56 + 0.8) * 0.26
            let edgeTaper = 0.60 + 0.40 * sin(.pi * progress)
            return 314 + offset * 179 + (primary + secondary) * amplitude * edgeTaper
        }

        func tangent(at progress: CGFloat) -> CGFloat {
            (waveY(at: progress + derivativeStep) - waveY(at: progress - derivativeStep)) / (2 * derivativeStep)
        }

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: waveY(at: 0)))
        let controlStep = step / 3
        let canvasWidth = CGFloat(width)
        for segment in 0..<curveCount {
            let start = CGFloat(segment) * step
            let end = CGFloat(segment + 1) * step
            let point = CGPoint(x: end * canvasWidth, y: waveY(at: end))
            let control1 = CGPoint(x: (start + controlStep) * canvasWidth,
                                   y: waveY(at: start) + tangent(at: start) * controlStep)
            let control2 = CGPoint(x: (end - controlStep) * canvasWidth,
                                   y: point.y - tangent(at: end) * controlStep)
            path.addCurve(to: point, control1: control1, control2: control2)
        }

        let hue = level < 0.5
            ? paleBlue.blended(withFraction: level * 2, of: seaBlue)
            : seaBlue.blended(withFraction: (level - 0.5) * 2, of: paleTurquoise)
        return Wave(path: path, tint: hue ?? seaBlue, opacity: 0.48 + 0.28 * strength,
                    lineWidth: index == 13 ? 1.12 : 0.80)
    }
}

private let waves = makeWaves()

private func drawWaves() {
    guard let context = NSGraphicsContext.current?.cgContext,
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return }
    context.saveGState()
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    for wave in waves {
        let shades = edgeStrength.map { wave.tint.withAlphaComponent(wave.opacity * $0).cgColor }
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: shades as CFArray,
                                        locations: fadeStops) else { continue }
        let outline = wave.path.copy(strokingWithWidth: wave.lineWidth, lineCap: .round,
                                     lineJoin: .round, miterLimit: 1)
        context.saveGState()
        context.addPath(outline)
        context.clip()
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0), options: [])
        context.restoreGState()
    }
    context.restoreGState()
}

private func svgNumber(_ value: CGFloat) -> String {
    String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
}

private func svgPath(_ path: CGPath) -> String {
    func coordinates(_ point: CGPoint) -> String { "\(svgNumber(point.x)) \(svgNumber(point.y))" }
    var commands: [String] = []
    path.applyWithBlock { pointer in
        let element = pointer.pointee
        switch element.type {
        case .moveToPoint:
            commands.append("M \(coordinates(element.points[0]))")
        case .addCurveToPoint:
            commands.append("C \(coordinates(element.points[0])) \(coordinates(element.points[1])) \(coordinates(element.points[2]))")
        default:
            break
        }
    }
    return commands.joined(separator: " ")
}

private func vectorBackground() -> String {
    let backgroundHex = String(format: "#%06X", backgroundShade)
    var gradients: [String] = []
    var paths: [String] = []
    for (index, wave) in waves.enumerated() {
        let tint = wave.tint.usingColorSpace(.sRGB) ?? wave.tint
        let red = Int((tint.redComponent * 255).rounded())
        let green = Int((tint.greenComponent * 255).rounded())
        let blue = Int((tint.blueComponent * 255).rounded())
        let hex = String(format: "#%02X%02X%02X", red, green, blue)
        let id = "wave-\(index)"
        let stops = zip(fadeStops, edgeStrength).map { offset, strength in
            "<stop offset=\"\(svgNumber(offset))\" stop-color=\"\(hex)\" stop-opacity=\"\(svgNumber(wave.opacity * strength))\"/>"
        }
        gradients.append("<linearGradient id=\"\(id)\" gradientUnits=\"userSpaceOnUse\" x1=\"0\" y1=\"0\" x2=\"\(width)\" y2=\"0\">\(stops.joined())</linearGradient>")
        paths.append("<path d=\"\(svgPath(wave.path))\" stroke=\"url(#\(id))\" stroke-width=\"\(svgNumber(wave.lineWidth))\"/>")
    }
    return """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(width) \(height)" width="\(width)" height="\(height)">
      <title>LEO Deck installer wave background</title>
      <defs>\(gradients.joined(separator: "\n    "))</defs>
      <rect width="\(width)" height="\(height)" fill="\(backgroundHex)"/>
      <g fill="none" stroke-linecap="round" stroke-linejoin="round">\(paths.joined(separator: "\n    "))</g>
    </svg>
    """
}

private func drawArtwork(version: String) {
    fill(rect(0, 0, CGFloat(width), CGFloat(height)), with: backgroundShade)
    drawWaves()
    let ink = color(0x101C30)
    let secondary = color(0x4C5868)

    color(0x39A66B).setFill()
    NSBezierPath(ovalIn: rect(34, 23.5, 7, 7)).fill()
    text("Native Kubernetes client for macOS", in: rect(48, 19, 506, 21),
         font: .systemFont(ofSize: 13, weight: .medium), color: secondary)
    drawBadge("📦  v\(version)", in: rect(766, 14, 102, 28),
              font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium))

    drawIconCard(centerX: appX)
    drawIconCard(centerX: applicationsX)
    fill(rect(381, 213.5, 58, 3), with: 0x344A5B)
    let arrowHead = NSBezierPath()
    arrowHead.move(to: point(438, 208.5))
    arrowHead.line(to: point(451, 215))
    arrowHead.line(to: point(438, 221.5))
    arrowHead.close()
    color(0x344A5B).setFill()
    arrowHead.fill()

    text("Apple silicon · macOS 26+", in: rect(34, 317, 370, 20),
         font: .systemFont(ofSize: 13, weight: .semibold), color: color(0x215C74), tracking: 0.6)
    text("LEO Deck", in: rect(33, 339, 610, 55), font: .systemFont(ofSize: 46, weight: .light), color: ink)
    text("Drag to Applications", in: rect(33, 387, 825, 58),
         font: .systemFont(ofSize: 44, weight: .bold), color: ink)
    text("After copying, open LEO Deck from Applications.", in: rect(34, 454, 710, 28),
         font: .systemFont(ofSize: 16, weight: .regular), color: secondary)
    text("Can’t open it? See the install guide   github.com/leoostudio/LEODeck", in: rect(34, 506, 800, 23),
         font: .systemFont(ofSize: 12, weight: .medium), color: secondary)
}

private func drawPreview(appIcon: NSImage, folderIcon: NSImage, version: String) {
    drawArtwork(version: version)
    for (center, icon, name) in [(appX, appIcon, "LEO Deck"), (applicationsX, folderIcon, "Applications")] {
        icon.draw(in: rect(CGFloat(center - iconSize / 2), CGFloat(iconY - iconSize / 2),
                           CGFloat(iconSize), CGFloat(iconSize)))
        text(name, in: rect(CGFloat(center - 61), 249, 122, 17),
             font: .systemFont(ofSize: 12, weight: .medium), color: color(0x162536), alignment: .center)
    }
}

private func render(scale: Int, draw: () -> Void) throws -> NSBitmapImageRep {
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width * scale, height: height * scale,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    context.interpolationQuality = .high
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    let bitmap = NSBitmapImageRep(cgImage: image)
    bitmap.size = NSSize(width: width, height: height)
    return bitmap
}

guard CommandLine.arguments.count == 4 else {
    fputs("Usage: render-artwork.swift <version> <app icon> <output directory>\n", stderr)
    exit(2)
}

let version = CommandLine.arguments[1]
let output = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
guard let appIcon = NSImage(contentsOfFile: CommandLine.arguments[2]),
      let folderIcon = NSImage(contentsOfFile: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/ApplicationsFolderIcon.icns") else {
    throw CocoaError(.fileReadCorruptFile)
}

let backgrounds = try [1, 2].map { scale in
    try render(scale: scale) { drawArtwork(version: version) }
}
let preview = try render(scale: 2) {
    drawPreview(appIcon: appIcon, folderIcon: folderIcon, version: version)
}
guard let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: backgrounds),
      let png = preview.representation(using: .png, properties: [:]) else {
    throw CocoaError(.fileWriteUnknown)
}
let layout: [String: Any] = [
    "width": width,
    "height": height,
    "iconSize": iconSize,
    "icons": ["LEO Deck.app": [appX, iconY], "Applications": [applicationsX, iconY]]
]
try tiff.write(to: output.appendingPathComponent("background.tiff"))
try png.write(to: output.appendingPathComponent("preview.png"))
try JSONSerialization.data(withJSONObject: layout).write(to: output.appendingPathComponent("layout.json"))
try vectorBackground().write(to: output.appendingPathComponent("wave-background.svg"), atomically: true, encoding: .utf8)

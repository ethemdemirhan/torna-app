// Draws the pictures of the brand. An original drawing: a wheel of seven slices, one of them pulled out.
// xcrun swift scripts/icon.swift icon <folder>.iconset          then: iconutil -c icns <folder>.iconset -o App/AppIcon.icns
// xcrun swift scripts/icon.swift logo <file>.png <name> light|dark
// xcrun swift scripts/icon.swift cover <file>.png <name> <tagline> <line>
import AppKit

func color(_ hex: Int, _ alpha: Double = 1) -> CGColor {
    CGColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: alpha)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func fill(_ path: CGPath, _ context: CGContext, from top: Int, to bottom: Int, _ high: Double, _ low: Double) {
    context.saveGState()
    context.addPath(path)
    context.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 512, y: high), end: CGPoint(x: 512, y: low),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

/// Draws on a square of 1,024 units. `side` is its size in pixels, because shadows ignore the scale and small icons need wider gaps.
func drawIcon(_ context: CGContext, side: Double) {
    let pixel = side / 1_024
    // The body keeps the margins that macOS expects.
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * pixel), blur: 24 * pixel, color: color(0x000000, 0.35))
    context.addPath(body)
    context.setFillColor(color(0x124048))
    context.fillPath()
    context.restoreGState()
    fill(body, context, from: 0x17636B, to: 0x0C2E36, 924, 100)

    let isSmall = side <= 32
    let gap = isSmall ? 58.0 : 34.0
    let round = isSmall ? 4.0 : 16.0
    let step = 2 * Double.pi / 7
    for index in 0..<7 {
        let isChosen = index == 0
        let start = Double.pi / 2 - Double(index) * step
        let middle = start - step / 2
        let shift = isChosen ? 30.0 : 0
        let center = CGPoint(x: 512 + shift * cos(middle), y: 512 + shift * sin(middle))
        // Half of the gap on each side, equally wide at the inner and the outer edge. The round line adds the rest.
        let (inner, outer) = (118 + round / 2, 304 - round / 2)
        func turn(_ radius: Double) -> Double { asin((gap + round) / 2 / radius) }
        let slice = CGMutablePath()
        slice.addArc(center: center, radius: outer, startAngle: start - turn(outer), endAngle: start - step + turn(outer), clockwise: true)
        slice.addArc(center: center, radius: inner, startAngle: start - step + turn(inner), endAngle: start - turn(inner), clockwise: false)
        slice.closeSubpath()
        let shape = CGMutablePath()
        shape.addPath(slice)
        shape.addPath(slice.copy(strokingWithWidth: round, lineCap: .round, lineJoin: .round, miterLimit: 1))
        context.saveGState()
        context.setShadow(offset: isChosen ? .zero : CGSize(width: 0, height: -6 * pixel), blur: (isChosen ? 44 : 14) * pixel,
                          color: isChosen ? color(0xFF8A3C, 0.65) : color(0x000000, 0.35))
        context.addPath(shape)
        context.setFillColor(isChosen ? color(0xFF8A3C) : color(0xE4EEED))
        context.fillPath()
        context.restoreGState()
        if isChosen { fill(shape, context, from: 0xFF7A2F, to: 0xFFAA4A, 840, 600) } else { fill(shape, context, from: 0xF6FAFA, to: 0xC4D6D5, 820, 210) }
    }
}

func icon(_ side: Int) -> CGImage {
    let context = canvas(side, side)
    context.scaleBy(x: Double(side) / 1_024, y: Double(side) / 1_024)
    drawIcon(context, side: Double(side))
    return context.makeImage()!
}

/// Not the system font: its license is made for interfaces, not for logos.
func line(_ text: String, _ size: Double, _ face: String, _ ink: CGColor) -> CTLine {
    guard let font = NSFont(name: "AvenirNext-\(face)", size: size) else { fatalError("font not found") }
    return CTLineCreateWithAttributedString(NSAttributedString(
        string: text, attributes: [.font: font, .init(kCTForegroundColorAttributeName as String): ink]))
}

func write(_ image: CGImage, _ file: URL) throws {
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: file)
}

let words = Array(CommandLine.arguments.dropFirst())
switch (words.first, words.count) {
case ("icon", 2):
    let folder = URL(filePath: words[1])
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            try write(icon(points * scale), folder.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
        }
    }
case ("logo", 4):
    let text = line(words[2], 190, "Bold", words[3] == "dark" ? color(0xF2F7F7) : color(0x0F3A42))
    let width = CTLineGetTypographicBounds(text, nil, nil, nil)
    let context = canvas(Int(300 + width + 30), 300)
    context.draw(icon(300), in: CGRect(x: 0, y: 0, width: 300, height: 300))
    context.textPosition = CGPoint(x: 296, y: 84)
    CTLineDraw(text, context)
    try write(context.makeImage()!, URL(filePath: words[1]))
case ("cover", 5):
    let context = canvas(1_280, 640)
    let gradient = CGGradient(colorsSpace: space, colors: [color(0x10474F), color(0x081E24)] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 640), end: CGPoint(x: 1_280, y: 0), options: [])
    context.draw(icon(440), in: CGRect(x: 70, y: 100, width: 440, height: 440))
    for (text, size, weight, ink, y) in [
        (words[2], 132.0, "Bold", color(0xFFFFFF), 342.0), (words[3], 34.0, "DemiBold", color(0xFFA45C), 270.0),
        (words[4], 27.0, "Medium", color(0xC9DADA), 212.0),
    ] {
        context.textPosition = CGPoint(x: 550, y: y)
        CTLineDraw(line(text, size, weight, ink), context)
    }
    try write(context.makeImage()!, URL(filePath: words[1]))
default: fatalError("see the usage at the top of this file")
}

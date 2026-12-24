import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import Observability

/// Draws plans onto pictures that are already decoded. The service uses it for results and the app for
/// previews, so both always look the same. All positions and widths are fractions, so any size works.
public enum PlanRenderer {
    /// Longer side of a collage.
    private static let collageSide = 12_000.0

    public static func apply(_ plan: ToolPlan, to image: CGImage) throws -> CGImage {
        switch plan {
        case .edit(let edit): try Self.edit(image, edit)
        case .crop(let area): try crop(image, area)
        case .annotate(let marks): try annotate(image, marks)
        case .frame(let style): try frame(image, style)
        case .redact(let areas): try redact(image, areas)
        default: throw CodedError(.conversionUnsupported)
        }
    }

    /// Reading order, every picture centred in its cell. `picture` gets the index and the longest useful side.
    public static func collage(
        _ style: CollageStyle, count: Int, cellSide: Int = 1_200, picture: (Int, Int) throws -> CGImage
    ) throws -> CGImage {
        guard count > 0 else { throw CodedError(.internalError) }
        let columns = min(style.columns, count)
        let rows = (count + columns - 1) / columns
        // Everything is planned for a cell of size 1 and then scaled.
        let units = (width: Double(columns) + style.spacing * Double(columns + 1), height: Double(rows) + style.spacing * Double(rows + 1))
        let cell = min(Double(cellSide), collageSide / max(units.width, units.height)).rounded(.down)
        guard cell >= 16 else { throw CodedError(.inputTooManyFiles) }
        let gap = (cell * style.spacing).rounded()
        let width = columns * Int(cell) + (columns + 1) * Int(gap)
        let height = rows * Int(cell) + (rows + 1) * Int(gap)
        return try draw(width: width, height: height, isOpaque: true, background: style.background) { context in
            for index in 0..<count {
                try autoreleasepool {
                    let picture = try picture(index, Int(cell))
                    let scale = cell / Double(max(picture.width, picture.height))
                    let size = CGSize(width: Double(picture.width) * scale, height: Double(picture.height) * scale)
                    let left = gap + Double(index % columns) * (cell + gap)
                    let bottom = Double(height) - Double(index / columns + 1) * (cell + gap)
                    context.draw(picture, in: CGRect(
                        x: left + (cell - size.width) / 2, y: bottom + (cell - size.height) / 2,
                        width: size.width, height: size.height))
                }
            }
        }
    }

    public static func draw(
        width: Int, height: Int, like image: CGImage? = nil, isOpaque: Bool, background: PlanColor? = nil,
        _ body: (CGContext) throws -> Void
    ) throws -> CGImage {
        guard (1...ToolPlan.maximumSide).contains(width), (1...ToolPlan.maximumSide).contains(height)
        else { throw CodedError(.inputTooManyPixels) }
        let own = image?.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        let alpha: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
        guard let space = own ?? CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: alpha.rawValue) else { throw CodedError(.conversionFailed) }
        context.interpolationQuality = .high
        if let background {
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        try body(context)
        guard let result = context.makeImage() else { throw CodedError(.conversionFailed) }
        return result
    }

    public static func isOpaque(_ image: CGImage) -> Bool { [.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo) }

    // MARK: Edit, crop and frame

    static func edit(_ image: CGImage, _ edit: ImageEdit) throws -> CGImage {
        let coloured = try adjust(image, edit)
        let isTurned = edit.quarterTurns % 2 == 1
        let upright = isTurned ? (width: image.height, height: image.width) : (width: image.width, height: image.height)
        let scale = edit.longerSide.map { Double($0) / Double(max(upright.width, upright.height)) } ?? 1
        let width = max(1, Int((Double(upright.width) * scale).rounded()))
        let height = max(1, Int((Double(upright.height) * scale).rounded()))
        return try draw(width: width, height: height, like: image, isOpaque: isOpaque(image)) { context in
            context.translateBy(x: Double(width) / 2, y: Double(height) / 2)
            // Core Graphics turns counterclockwise. Flips come first, as in the editor.
            context.rotate(by: -Double(edit.quarterTurns) * .pi / 2)
            context.scaleBy(x: edit.flipsHorizontally ? -1 : 1, y: edit.flipsVertically ? -1 : 1)
            let size = isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            context.draw(coloured, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        }
    }

    private static func adjust(_ image: CGImage, _ edit: ImageEdit) throws -> CGImage {
        guard edit.exposure != 0 || edit.contrast != 0 || edit.saturation != 0 || edit.warmth != 0 else { return image }
        var result = CIImage(cgImage: image)
        let extent = result.extent
        if edit.exposure != 0 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = result
            filter.ev = Float(edit.exposure * 2)
            result = filter.outputImage ?? result
        }
        if edit.contrast != 0 || edit.saturation != 0 {
            let filter = CIFilter.colorControls()
            filter.inputImage = result
            filter.contrast = Float(1 + edit.contrast * 0.5)
            filter.saturation = Float(1 + edit.saturation)
            result = filter.outputImage ?? result
        }
        if edit.warmth != 0 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = result
            filter.neutral = CIVector(x: 6_500 + edit.warmth * 2_500, y: 0)
            filter.targetNeutral = CIVector(x: 6_500, y: 0)
            result = filter.outputImage ?? result
        }
        guard let output = CIContext().createCGImage(
            result, from: extent, format: .RGBA8, colorSpace: image.colorSpace ?? CGColorSpaceCreateDeviceRGB())
        else { throw CodedError(.conversionFailed) }
        return output
    }

    private static func crop(_ image: CGImage, _ area: UnitRect) throws -> CGImage {
        let pixels = area.pixels(width: image.width, height: image.height)
        // Drawn into a new picture, because a cropped CGImage still refers to all pixels of its source.
        return try draw(width: pixels.width, height: pixels.height, like: image, isOpaque: isOpaque(image)) {
            $0.draw(image, in: CGRect(
                x: -pixels.x, y: pixels.y + pixels.height - image.height, width: image.width, height: image.height))
        }
    }

    private static func frame(_ image: CGImage, _ style: FrameStyle) throws -> CGImage {
        let shorter = Double(min(image.width, image.height))
        let border = Int((shorter * style.width).rounded())
        return try draw(
            width: image.width + 2 * border, height: image.height + 2 * border, like: image, isOpaque: true,
            background: style.color
        ) { context in
            let area = CGRect(x: border, y: border, width: image.width, height: image.height)
            let radius = shorter * style.cornerRadius
            context.addPath(CGPath(roundedRect: area, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
            context.draw(image, in: area)
        }
    }

    // MARK: Annotate

    private static func annotate(_ image: CGImage, _ marks: [Annotation]) throws -> CGImage {
        let (width, height) = (Double(image.width), Double(image.height))
        func point(_ value: UnitPoint2D) -> CGPoint { CGPoint(x: value.x * width, y: (1 - value.y) * height) }
        func rect(_ value: UnitRect) -> CGRect {
            CGRect(x: value.x * width, y: (1 - value.y - value.height) * height, width: value.width * width, height: value.height * height)
        }
        return try draw(width: image.width, height: image.height, like: image, isOpaque: isOpaque(image)) { context in
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            for mark in marks {
                let line = max(1, mark.lineWidth * max(width, height))
                context.saveGState()
                defer { context.restoreGState() }
                context.setStrokeColor(mark.color.cgColor)
                context.setFillColor(mark.color.cgColor)
                context.setLineWidth(line)
                switch mark.shape {
                case .rectangle(let area): context.stroke(rect(area).insetBy(dx: line / 2, dy: line / 2))
                case .ellipse(let area): context.strokeEllipse(in: rect(area).insetBy(dx: line / 2, dy: line / 2))
                case .highlight(let area):
                    context.setBlendMode(.multiply)
                    context.setAlpha(0.45)
                    context.fill(rect(area))
                case .line(let points):
                    context.addLines(between: points.map(point))
                    context.strokePath()
                case .arrow(let start, let end): drawArrow(context, from: point(start), to: point(end), line: line)
                case .text(let text, let position, let size):
                    drawText(context, text, at: point(position), height: size * height, color: mark.color, width: width)
                }
            }
        }
    }

    private static func drawArrow(_ context: CGContext, from start: CGPoint, to end: CGPoint, line: Double) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let head = min(line * 5, hypot(end.x - start.x, end.y - start.y))
        // The line ends inside the head, so that its round cap does not blunt the tip.
        context.addLines(between: [start, CGPoint(x: end.x - cos(angle) * head * 0.7, y: end.y - sin(angle) * head * 0.7)])
        context.strokePath()
        context.move(to: end)
        for side in [-0.45, 0.45] {
            context.addLine(to: CGPoint(x: end.x - cos(angle + side) * head, y: end.y - sin(angle + side) * head))
        }
        context.closePath()
        context.fillPath()
    }

    /// `position` is the top left corner. Long lines wrap at the right edge.
    private static func drawText(
        _ context: CGContext, _ text: String, at position: CGPoint, height: Double, color: PlanColor, width: Double
    ) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, max(1, height), nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, max(1, height), nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
        ])
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        let area = CGRect(x: position.x, y: 0, width: max(height, width - position.x), height: max(1, position.y))
        context.textMatrix = .identity
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: area, transform: nil), nil), context)
    }

    // MARK: Redact

    /// The hidden pixels are replaced before the picture is encoded, so the file never contains them.
    private static func redact(_ image: CGImage, _ areas: [Redaction]) throws -> CGImage {
        try draw(width: image.width, height: image.height, like: image, isOpaque: isOpaque(image)) { context in
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            context.setShouldAntialias(false)
            // Solid areas come last, so nothing can shine through where areas overlap.
            for redaction in areas.sorted(by: { $0.style != .solid && $1.style == .solid }) {
                let pixels = redaction.area.pixels(width: image.width, height: image.height)
                let target = CGRect(x: pixels.x, y: image.height - pixels.y - pixels.height, width: pixels.width, height: pixels.height)
                guard redaction.style != .solid else {
                    context.setBlendMode(.copy)
                    context.setFillColor(PlanColor.black.cgColor)
                    context.fill(target)
                    continue
                }
                guard let part = image.cropping(to: CGRect(x: pixels.x, y: pixels.y, width: pixels.width, height: pixels.height))
                else { throw CodedError(.conversionFailed) }
                let longer = max(pixels.width, pixels.height)
                let blocks = redaction.style == .pixelate ? 8 : 6
                let small = try draw(
                    width: max(1, pixels.width * blocks / longer), height: max(1, pixels.height * blocks / longer),
                    like: image, isOpaque: isOpaque(image)
                ) { $0.draw(part, in: CGRect(x: 0, y: 0, width: $0.width, height: $0.height)) }
                context.saveGState()
                context.clip(to: target)
                context.setBlendMode(.copy)
                context.interpolationQuality = redaction.style == .pixelate ? .none : .high
                context.draw(small, in: target)
                context.restoreGState()
            }
        }
    }
}

extension PlanColor {
    public var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
}

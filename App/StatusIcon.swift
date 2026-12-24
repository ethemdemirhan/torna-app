import AppKit

/// The wheel of the app icon for the menu bar. As a template macOS colours it for light and dark menu bars.
enum StatusIcon {
    static func make(_ description: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { area in
            let step = 360.0 / 7
            for index in 0..<7 {
                let start = 90 - Double(index) * step
                let middle = (start - step / 2) * .pi / 180
                let shift = index == 0 ? 1.3 : 0
                let center = NSPoint(x: area.midX + shift * cos(middle), y: area.midY + shift * sin(middle))
                // Wider angles inside keep the gaps between the slices equally wide.
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: 7.3, startAngle: start - 5, endAngle: start - step + 5, clockwise: true)
                path.appendArc(withCenter: center, radius: 3, startAngle: start - step + 12, endAngle: start - 12, clockwise: false)
                path.close()
                NSColor.black.setFill()
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}

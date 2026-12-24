import AppKit
import SwiftUI
import ToolPlan

/// Shows a picture or a movie and reports drags in fractions of its size. `picture` keeps its own proportions.
struct ToolCanvas<Picture: View, Overlay: View>: View {
    let label: String
    /// Start, current position and whether the mouse button was released.
    let drag: ((UnitPoint2D, UnitPoint2D, Bool, CGSize) -> Void)?
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let overlay: (CGSize) -> Overlay

    var body: some View {
        picture()
            .overlay {
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        Color.clear
                        overlay(geometry.size)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { report($0, false, geometry.size) }
                        .onEnded { report($0, true, geometry.size) }, including: drag == nil ? .none : .all)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: label))
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func report(_ value: DragGesture.Value, _ isEnded: Bool, _ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        func unit(_ point: CGPoint) -> UnitPoint2D {
            UnitPoint2D(x: min(max(point.x / size.width, 0), 1), y: min(max(point.y / size.height, 0), 1))
        }
        drag?(unit(value.startLocation), unit(value.location), isEnded, size)
    }
}

/// The part that is cut away is darkened. Handles are only a hint, the whole edge can be dragged.
struct CropOverlay: View {
    let area: UnitRect
    let size: CGSize

    var body: some View {
        let frame = CGRect(x: area.x * size.width, y: area.y * size.height, width: area.width * size.width, height: area.height * size.height)
        ZStack {
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(frame)
            }
            .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
            Path(frame).stroke(.white, lineWidth: 1.5)
            Path { path in
                for part in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: frame.minX + frame.width * part, y: frame.minY))
                    path.addLine(to: CGPoint(x: frame.minX + frame.width * part, y: frame.maxY))
                    path.move(to: CGPoint(x: frame.minX, y: frame.minY + frame.height * part))
                    path.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + frame.height * part))
                }
            }
            .stroke(.white.opacity(0.4), lineWidth: 0.5)
            ForEach(0..<4, id: \.self) { corner in
                Rectangle().fill(.white).frame(width: 9, height: 9)
                    .position(x: corner % 2 == 0 ? frame.minX : frame.maxX, y: corner < 2 ? frame.minY : frame.maxY)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Position and size in percent. This is the way to place an area without a mouse.
struct AreaFields: View {
    let area: UnitRect
    let labels: [String]
    let change: (UnitRect) -> Void

    var body: some View {
        ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
            TextField(value: Binding(get: { value(index) }, set: { set(index, $0) }), format: .number.precision(.fractionLength(0...1))) {
                Text(verbatim: label)
            }
        }
    }

    private func value(_ index: Int) -> Double { [area.x, area.y, area.width, area.height][index] * 100 }

    private func set(_ index: Int, _ percent: Double) {
        let smallest = CropDrag.minimumSide
        let value = min(max(percent / 100, 0), 1)
        var new = area
        switch index {
        case 0: new.x = min(value, 1 - new.width)
        case 1: new.y = min(value, 1 - new.height)
        case 2: new.width = min(max(value, smallest), 1 - new.x)
        default: new.height = min(max(value, smallest), 1 - new.y)
        }
        if new != area { change(new) }
    }
}

extension PlanColor {
    var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }

    init(_ color: Color) {
        let color = NSColor(color).usingColorSpace(.sRGB) ?? .black
        func part(_ value: CGFloat) -> Double { min(max(Double(value), 0), 1) }
        self.init(red: part(color.redComponent), green: part(color.greenComponent), blue: part(color.blueComponent))
    }
}

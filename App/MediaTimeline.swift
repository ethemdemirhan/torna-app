import Localization
import SwiftUI
import ToolPlan

/// The whole recording from left to right. A click moves the playhead, the ends of the marked part can be dragged.
struct MediaTimeline: View {
    enum Handle { case start, end, playhead }

    private static let reach = 8.0
    /// Room at both sides, so that a handle at the very start or end can be taken.
    private static let inset = 8.0
    let seconds: Double
    let time: Double
    /// The part that is kept, or the selected redaction.
    let span: TimeSpan?
    let others: [TimeSpan]
    let cuts: [Double]
    let waveform: CGImage?
    let label: String
    let move: (Handle, Double, _ isEnded: Bool) -> Void
    @State private var dragged: Handle?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - 2 * Self.inset, 1)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                if let waveform { Image(decorative: waveform, scale: 1).resizable() }
                ForEach(Array(others.enumerated()), id: \.offset) { _, other in bar(other, width).fill(.red.opacity(0.25)) }
                if let span {
                    bar(span, width).fill(Color.accentColor.opacity(0.25))
                    ForEach([span.start, span.end], id: \.self) { edge in
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor).frame(width: 5)
                            .offset(x: position(edge, width) - 2.5)
                    }
                }
                ForEach(cuts, id: \.self) { cut in
                    Rectangle().fill(.orange).frame(width: 2).offset(x: position(cut, width) - 1)
                }
                Rectangle().fill(.primary).frame(width: 1.5).offset(x: position(time, width) - 0.75)
            }
            .padding(.horizontal, Self.inset)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag($0, width, false) }
                .onEnded { drag($0, width, true); dragged = nil })
        }
        .frame(height: 48)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: TimeText.string(time)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(.playhead, time + 1, true)
            case .decrement: move(.playhead, time - 1, true)
            @unknown default: break
            }
        }
    }

    private func position(_ value: Double, _ width: Double) -> Double { min(max(value / max(seconds, 0.001), 0), 1) * width }

    private func bar(_ span: TimeSpan, _ width: Double) -> Path {
        let start = position(span.start, width)
        return Path(CGRect(x: start, y: 0, width: max(1, position(span.end, width) - start), height: 48))
    }

    private func drag(_ value: DragGesture.Value, _ width: Double, _ isEnded: Bool) {
        if dragged == nil {
            let x = value.startLocation.x - Self.inset
            // The end is asked first, because both are at the same place in a very short part.
            dragged = if let span, abs(position(span.end, width) - x) <= Self.reach { .end }
                else if let span, abs(position(span.start, width) - x) <= Self.reach { .start } else { .playhead }
        }
        if let dragged { move(dragged, min(max((value.location.x - Self.inset) / width, 0), 1) * seconds, isEnded) }
    }
}

/// A time that can be typed, such as 1:23.45.
struct TimeField: View {
    let label: String
    let seconds: Double
    let change: (Double) -> Void
    @State private var typed = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(text: $typed) { Text(verbatim: label) }
            .monospacedDigit()
            .focused($isFocused)
            .onAppear { typed = TimeText.string(seconds) }
            .onChange(of: seconds) { typed = TimeText.string(seconds) }
            .onChange(of: isFocused) { if !isFocused { commit() } }
            .onSubmit(commit)
    }

    private func commit() {
        // Unchanged text would round the exact value.
        if typed != TimeText.string(seconds), let value = TimeText.seconds(typed) { change(value) }
        typed = TimeText.string(seconds)
    }
}

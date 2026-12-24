import Foundation
import Observability
import Testing
@testable import ToolPlan

@Suite struct ToolPlanTests {
    private static let area = UnitRect(x: 0.1, y: 0.2, width: 0.5, height: 0.8)
    static let valid: [ToolPlan] = [
        .compress(.quality(0.5)), .compress(.targetBytes(200_000)), .readMetadata,
        .writeMetadata(MetadataChange(removesLocation: true, values: [.title: "t", .author: ""])), .edit(ImageEdit()),
        .crop(area), .annotate([
            Annotation(shape: .text("a", at: UnitPoint2D(x: 0, y: 1), size: 0.1), color: .black, lineWidth: 0),
            Annotation(shape: .arrow(from: UnitPoint2D(x: 0, y: 0), to: UnitPoint2D(x: 1, y: 1)), color: .white, lineWidth: 0.01),
        ]),
        .frame(FrameStyle(width: 0.1, cornerRadius: 0, color: .white)),
        .collage(CollageStyle(columns: 2, spacing: 0.05, background: .white)), .redact([Redaction(area: area)]),
        .imagesToPDF(.a4), .merge, .split(.every(1)), .split(.ranges([1...3, 5...5])),
        .organize([PagePlan(number: 2, quarterTurns: 1)]), .extractArchive, .readQR,
        .trim(TimeSpan(start: 1, end: 2)), .speed(2), .join, .splitMedia([1, 2.5]), .snapshot(0), .mute, .normalize(-16),
        .channels(.swap), .audioToVideo(SoundPicture(background: .black, wave: .white)), .inspectMedia(.trim),
        .redactMedia(MediaRedaction(
            areas: [TimedRedaction(Redaction(area: area), during: TimeSpan(start: 0, end: 1))], silences: [TimeSpan(start: 3, end: 4)])),
    ]

    @Test(arguments: valid) func survivesTheMessageFormat(_ plan: ToolPlan) throws {
        try plan.validate()
        #expect(try JSONDecoder().decode(ToolPlan.self, from: JSONEncoder().encode(plan)) == plan)
    }

    @Test func everyToolHasAPlan() { #expect(Set(Self.valid.map(\.tool)) == Set(Tool.allCases)) }

    static let invalid: [ToolPlan] = {
        var edit = ImageEdit()
        edit.exposure = .nan
        var huge = ImageEdit()
        huge.longerSide = 1_000_000
        return [
            .compress(.quality(0)), .compress(.quality(.infinity)), .compress(.targetBytes(-1)), .edit(edit), .edit(huge),
            .crop(UnitRect(x: 0.6, y: 0, width: 0.5, height: 1)), .crop(UnitRect(x: .nan, y: 0, width: 1, height: 1)),
            .crop(UnitRect(x: 0, y: 0, width: 0, height: 1)), .annotate([]), .redact([]),
            .redact(Array(repeating: Redaction(area: .full), count: 501)),
            .annotate([Annotation(shape: .line([UnitPoint2D(x: 0, y: 0)]), color: .black, lineWidth: 0.01)]),
            .frame(FrameStyle(width: 2, cornerRadius: 0, color: .black)),
            .collage(CollageStyle(columns: 0, spacing: 0, background: .black)),
            .split(.every(0)), .split(.ranges([])), .split(.ranges([0...1])), .organize([]),
            .organize([PagePlan(number: 0)]), .organize([PagePlan(number: 1, quarterTurns: 9)]),
            .writeMetadata(MetadataChange(values: [.title: String(repeating: "a", count: 2_001)])),
            .trim(TimeSpan(start: 2, end: 2)), .trim(TimeSpan(start: -1, end: 2)), .trim(TimeSpan(start: .nan, end: 2)),
            .trim(TimeSpan(start: 0, end: 90_000)), .speed(0), .speed(.nan), .speed(100), .splitMedia([]), .splitMedia([2, 1]),
            .splitMedia([1, 1.01]), .splitMedia([.nan]), .splitMedia((1...100).map(Double.init)), .snapshot(-1), .snapshot(.infinity),
            .normalize(3), .redactMedia(MediaRedaction()),
            .redactMedia(MediaRedaction(silences: Array(repeating: TimeSpan(start: 0, end: 1), count: 501))),
            .audioToVideo(SoundPicture(background: PlanColor(red: 2, green: 0, blue: 0), wave: .white)),
        ]
    }()

    @Test(arguments: invalid) func refusesPlansOutsideTheLimits(_ plan: ToolPlan) {
        #expect(throws: CodedError(.toolPlanInvalid)) { try plan.validate() }
    }

    @Test func pixelsAlwaysCoverTheWholeArea() {
        #expect(UnitRect.full.pixels(width: 7, height: 3) == PixelRect(x: 0, y: 0, width: 7, height: 3))
        #expect(UnitRect(x: 0.15, y: 0.5, width: 0.1, height: 0.5).pixels(width: 10, height: 10)
            == PixelRect(x: 1, y: 5, width: 2, height: 5))
        // Exact pixel borders do not grow because of rounding.
        #expect(UnitRect(x: 0.1, y: 0.3, width: 0.2, height: 0.3).pixels(width: 10, height: 10)
            == PixelRect(x: 1, y: 3, width: 2, height: 3))
        #expect(UnitRect(x: 0.999, y: 0.999, width: 0.0001, height: 0.0001).pixels(width: 4, height: 4)
            == PixelRect(x: 3, y: 3, width: 1, height: 1))
    }
}

@Suite struct CropDragTests {
    private let area = UnitRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)

    private func drag(_ from: (Double, Double), _ to: (Double, Double), in area: UnitRect? = nil, ratio: Double? = nil) -> UnitRect {
        CropDrag(area ?? self.area, at: UnitPoint2D(x: from.0, y: from.1), reach: (0.02, 0.02))
            .area(to: UnitPoint2D(x: to.0, y: to.1), ratio: ratio)
    }

    private func isNear(_ a: UnitRect, _ x: Double, _ y: Double, _ width: Double, _ height: Double) -> Bool {
        zip([a.x, a.y, a.width, a.height], [x, y, width, height]).allSatisfy { abs($0 - $1) < 1e-9 }
    }

    @Test func movesInsideThePicture() {
        #expect(isNear(drag((0.4, 0.4), (0.5, 0.3)), 0.3, 0.1, 0.4, 0.4))
        #expect(isNear(drag((0.4, 0.4), (1, 1)), 0.6, 0.6, 0.4, 0.4))
    }

    @Test func edgesAndCornersKeepTheOppositeSide() {
        #expect(isNear(drag((0.6, 0.6), (0.8, 0.7)), 0.2, 0.2, 0.6, 0.5))
        #expect(isNear(drag((0.2, 0.4), (0.1, 0.9)), 0.1, 0.2, 0.5, 0.4))
        #expect(isNear(drag((0.2, 0.2), (0.7, 0.7)), 0.6, 0.6, 0.1, 0.1), "a corner may be pulled past the other one")
    }

    @Test func aDragElsewhereStartsANewArea() {
        #expect(isNear(drag((0.9, 0.9), (0.7, 0.8)), 0.7, 0.8, 0.2, 0.1))
        #expect(isNear(drag((0.5, 0.5), (0.6, 0.7), in: .full), 0.5, 0.5, 0.1, 0.2))
    }

    @Test func theShapeStaysLockedAndInside() {
        #expect(isNear(drag((0.6, 0.6), (0.8, 0.7), ratio: 1), 0.2, 0.2, 0.6, 0.6))
        for point in [(1.0, 1.0), (0, 0), (0.9, 0.1), (0.3, 1)] {
            for start in [(0.6, 0.6), (0.2, 0.2), (0.6, 0.4), (0.4, 0.2)] {
                let result = drag(start, point, ratio: 2)
                #expect(abs(result.width / result.height - 2) < 1e-6 && result.x >= 0 && result.y >= 0)
                #expect(result.x + result.width <= 1 + 1e-9 && result.y + result.height <= 1 + 1e-9)
            }
        }
        #expect(isNear(CropDrag.centred(ratio: 0.5), 0.25, 0, 0.5, 1))
    }

    @Test func pageRangesAreRead() {
        #expect(PDFSplit.ranges("1-3, 5", pageCount: 5) == .ranges([1...3, 5...5]))
        for text in ["", "0-2", "3-1", "1-9", "a", "1,,2", "1-2-3", "-"] { #expect(PDFSplit.ranges(text, pageCount: 5) == nil, "\(text)") }
    }
}

@Suite struct TimelineTests {
    @Test(arguments: [(0.0, "0:00.00"), (3.456, "0:03.46"), (59.999, "1:00.00"), (75.5, "1:15.50"), (3_723.4, "1:02:03.40")])
    func timesAreWritten(_ seconds: Double, _ text: String) { #expect(TimeText.string(seconds) == text) }

    @Test(arguments: [("3", 3.0), ("3.5", 3.5), ("3,5", 3.5), ("1:15.5", 75.5), ("1:02:03.4", 3_723.4), (" 0:00.00 ", 0)])
    func timesAreRead(_ text: String, _ seconds: Double) { #expect(TimeText.seconds(text) == seconds) }

    @Test(arguments: ["", "a", "-1", "1:", ":1", "1:2:3:4", "1.5:3", "1e3", "nan", "99:00:00"])
    func otherTextIsNoTime(_ text: String) { #expect(TimeText.seconds(text) == nil) }

    @Test func rangesStayValid() {
        let span = TimeSpan(start: 2, end: 5)
        #expect(TimelineEdit.setStart(3, of: span, seconds: 10) == TimeSpan(start: 3, end: 5))
        #expect(TimelineEdit.setStart(7, of: span, seconds: 10) == TimeSpan(start: 4.9, end: 5))
        #expect(TimelineEdit.setStart(-7, of: span, seconds: 10).start == 0)
        #expect(TimelineEdit.setEnd(1, of: span, seconds: 10) == TimeSpan(start: 2, end: 2.1))
        #expect(TimelineEdit.setEnd(70, of: span, seconds: 10).end == 10)
    }

    @Test func cutsAreSortedAndApart() {
        #expect(TimelineEdit.adding(3, to: [1, 5], seconds: 10) == [1, 3, 5])
        for cut in [0.05, 9.95, 1.05, -3, 12] { #expect(TimelineEdit.adding(cut, to: [1, 5], seconds: 10) == [1, 5]) }
        #expect(TimelineEdit.parts([1, 5], seconds: 10).map(\.seconds) == [1, 4, 5])
    }

    @Test func factsFromTheServiceAreChecked() throws {
        func read(_ facts: MediaFacts) throws { _ = try ToolReport(reading: JSONEncoder().encode(ToolReport(entries: [], media: facts))) }
        try read(MediaFacts(seconds: 3, width: 100, height: 50, hasSound: true, framesPerSecond: 30))
        for facts in [
            MediaFacts(seconds: 0, width: 1, height: 1, hasSound: true, framesPerSecond: 30),
            MediaFacts(seconds: 9_999_999, width: 1, height: 1, hasSound: true, framesPerSecond: 30),
            MediaFacts(seconds: 1, width: -1, height: 1, hasSound: true, framesPerSecond: 30),
            MediaFacts(seconds: 1, width: 0, height: 9, hasSound: true, framesPerSecond: 30),
        ] { #expect(throws: CodedError(.serviceProtocolError)) { try read(facts) } }
    }
}

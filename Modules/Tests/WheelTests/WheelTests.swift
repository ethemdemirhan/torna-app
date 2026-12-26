import Foundation
import Observability
import Testing
@testable import Wheel

@Suite struct WheelLayoutTests {
    private func layout(_ count: Int) -> WheelLayout { WheelLayout(innerRadius: 40, outerRadius: 120, sliceCount: count) }

    @Test func centerAndOutsideAreNotSlices() {
        #expect(layout(4).hit(x: 0, y: 0) == .center)
        #expect(layout(4).hit(x: 0, y: 39.9) == .center)
        #expect(layout(4).hit(x: 0, y: 121) == .outside)
        #expect(layout(0).hit(x: 0, y: 80) == .outside)
    }

    @Test func slicesRunClockwiseFromTheTop() {
        #expect(layout(4).hit(x: 0, y: 80) == .slice(0))
        #expect(layout(4).hit(x: 80, y: 0) == .slice(1))
        #expect(layout(4).hit(x: 0, y: -80) == .slice(2))
        #expect(layout(4).hit(x: -80, y: 0) == .slice(3))
        #expect(layout(4).hit(x: -5, y: 80) == .slice(0))
    }

    @Test(arguments: 1...12) func everyLabelLiesInItsOwnSlice(_ count: Int) {
        for slice in 0..<count {
            let point = layout(count).labelCenter(of: slice)
            #expect(layout(count).hit(x: point.x, y: point.y) == .slice(slice))
        }
    }

    @Test func oneSliceFillsTheRing() {
        for angle in stride(from: 0.0, to: 2 * .pi, by: 0.1) {
            #expect(layout(1).hit(x: sin(angle) * 80, y: cos(angle) * 80) == .slice(0))
        }
    }

    @Test func arrowKeysWrap() {
        #expect(layout(3).moving(from: nil, by: 1) == 0)
        #expect(layout(3).moving(from: nil, by: -1) == 2)
        #expect(layout(3).moving(from: 2, by: 1) == 0)
        #expect(layout(3).moving(from: 0, by: -1) == 2)
        #expect(layout(0).moving(from: nil, by: 1) == nil)
    }
}

@Suite struct DragTrackerTests {
    @Test func opensOncePerKeyPress() {
        var tracker = DragTracker(changeCount: 5)
        tracker.mouseDown(changeCount: 5)
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: nil) == nil)
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: .convert) == .open(.convert))
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: .convert) == nil)
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: nil) == nil)
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: .convert) == .open(.convert))
        #expect(tracker.update(changeCount: 6, isButtonDown: false, key: .convert) == .end)
        #expect(tracker.update(changeCount: 6, isButtonDown: false, key: .convert) == nil)
    }

    @Test func keyHeldBeforeTheDragOpensTheWheel() {
        var tracker = DragTracker(changeCount: 1)
        tracker.mouseDown(changeCount: 1)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .convert) == .open(.convert))
    }

    @Test func movingAWindowOrSelectingTextDoesNothing() {
        var tracker = DragTracker(changeCount: 1)
        tracker.mouseDown(changeCount: 1)
        #expect(tracker.update(changeCount: 1, isButtonDown: true, key: .convert) == nil)
        #expect(tracker.update(changeCount: 1, isButtonDown: false, key: .convert) == nil)
    }

    @Test func anOldDragDoesNotCountForTheNextClick() {
        var tracker = DragTracker(changeCount: 1)
        tracker.mouseDown(changeCount: 9)
        #expect(tracker.update(changeCount: 9, isButtonDown: true, key: .convert) == nil)
    }

    @Test func aDragCancelledWithEscapeStaysOver() {
        var tracker = DragTracker(changeCount: 1)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .convert) == .open(.convert))
        tracker.dragEnded(changeCount: 2)
        // The button is still down. Neither the held key nor a new key press may reopen the wheel.
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .convert) == nil)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: nil) == nil)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .convert) == nil)
        #expect(tracker.update(changeCount: 2, isButtonDown: false, key: nil) == nil)
        // The next drag works again.
        tracker.mouseDown(changeCount: 2)
        #expect(tracker.update(changeCount: 3, isButtonDown: true, key: .actions) == .open(.actions))
    }

    @Test(arguments: [WheelKind.convert, .tools, .actions])
    func aDragOffTheShelfOpensNoWheel(key: WheelKind) {
        var tracker = DragTracker(changeCount: 4)
        tracker.ignoreDrag()
        // The counter moves with every drag, and the key may be pressed, released and pressed again.
        #expect(tracker.update(changeCount: 5, isButtonDown: true, key: nil) == nil)
        #expect(tracker.update(changeCount: 5, isButtonDown: true, key: key) == nil)
        #expect(tracker.update(changeCount: 5, isButtonDown: true, key: nil) == nil)
        #expect(tracker.update(changeCount: 5, isButtonDown: true, key: key) == nil)
        #expect(tracker.update(changeCount: 5, isButtonDown: false, key: key) == nil)
        // The next drag from another app works again.
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: key) == .open(key))
    }

    /// The release of a drag in this app is not always seen, so the next press ends the pause as well.
    @Test func aPressEndsThePauseAfterADragOffTheShelf() {
        var tracker = DragTracker(changeCount: 4)
        tracker.ignoreDrag()
        tracker.mouseDown(changeCount: 5)
        #expect(tracker.update(changeCount: 6, isButtonDown: true, key: .convert) == .open(.convert))
    }

    @Test func eachKeyOpensItsOwnWheel() {
        var tracker = DragTracker(changeCount: 1)
        tracker.mouseDown(changeCount: 1)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .actions) == .open(.actions))
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .actions) == nil)
        #expect(tracker.update(changeCount: 2, isButtonDown: true, key: .convert) == .open(.convert))
        #expect(tracker.update(changeCount: 2, isButtonDown: false, key: .convert) == .end)
    }
}

@Suite struct EdgeSnapTests {
    private let screen = CGRect(x: 0, y: 0, width: 1_000, height: 800)

    @Test func snapsOnlyNearAnEdge() {
        let size = CGSize(width: 200, height: 300)
        func snap(_ x: Double, _ y: Double) -> CGPoint {
            EdgeSnap.origin(of: CGRect(origin: CGPoint(x: x, y: y), size: size), in: screen, distance: 24)
        }
        #expect(snap(400, 300) == CGPoint(x: 400, y: 300))
        #expect(snap(20, 300) == CGPoint(x: 0, y: 300))
        #expect(snap(785, 300) == CGPoint(x: 800, y: 300))
        #expect(snap(790, 490) == CGPoint(x: 800, y: 500))
    }

    @Test func bringsAWindowBackOntoTheScreen() {
        let frame = CGRect(x: 950, y: -200, width: 200, height: 300)
        #expect(EdgeSnap.origin(of: frame, in: screen, distance: 24) == CGPoint(x: 800, y: 0))
    }
}

@MainActor
@Suite struct WheelPreferencesTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func aKeyBelongsToOneWheel() {
        var keys = WheelKeys.standard
        #expect(keys.kind(pressed: [.shift]) == .convert && keys.kind(pressed: [.control]) == .actions)
        #expect(keys.kind(pressed: [.command]) == .tools)
        #expect(keys.kind(pressed: []) == nil && keys.kind(pressed: [.shift, .control]) == nil)
        keys.set(.control, for: .convert)
        #expect(keys[.convert] == .control && keys[.actions] == .shift)
        keys.set(nil, for: .actions)
        #expect(keys.kind(pressed: [.shift]) == nil && keys.kind(pressed: [.control]) == .convert)
    }

    @Test func choicesAreKept() throws {
        try withDefaults { defaults throws in
            let first = WheelPreferences(defaults: defaults)
            #expect(first.keys == .standard && first.hiddenFormats.isEmpty && first.hiddenActions.isEmpty && first.hiddenTools.isEmpty)
            first.keys.set(.option, for: .convert)
            first.keys.set(nil, for: .actions)
            #expect(first.size == .medium)
            first.size = .large
            first.hiddenFormats = [.bmp]
            first.hiddenActions = [.terminal]
            first.hiddenTools = [.collage]
            let second = WheelPreferences(defaults: defaults)
            #expect(second.keys[.convert] == .option && second.keys[.actions] == nil)
            #expect(second.size == .large)
            #expect(second.hiddenFormats == [.bmp] && second.hiddenActions == [.terminal] && second.hiddenTools == [.collage])
        }
    }

    @Test func damagedSettingsAreHarmless() throws {
        try withDefaults { defaults throws in
            defaults.set("control", forKey: "wheelKey.convert")
            defaults.set("junk", forKey: "wheelKey.actions")
            defaults.set(["junk", "png"], forKey: "wheelHiddenFormats")
            defaults.set("huge", forKey: "wheelSize")
            let preferences = WheelPreferences(defaults: defaults)
            #expect(preferences.keys[.convert] == .control && preferences.keys[.actions] == nil)
            #expect(preferences.hiddenFormats == [.png] && preferences.size == .medium)
        }
    }
}

import AppKit
import Testing
@testable import Underlay

private let left = ["0", "0", "150", "1440", "900"]
private let right = ["1", "1440", "0", "960", "1200"]

@Test func pointerLayoutMapsUnequalOffsetOutputs() throws {
    let layout = try #require(PointerLayout(right + left))
    // 2400 × 1200 desktop: the center of the left display is (720, 600).
    #expect(layout.fraction(scanout: 0, x: 0.5, y: 0.5) == CGPoint(x: 0.3, y: 0.5))
    #expect(layout.fraction(scanout: 1, x: 0.5, y: 0.25) == CGPoint(x: 0.8, y: 0.25))
    let edge = try #require(layout.fraction(scanout: 0, x: 1, y: 0.5))
    #expect(edge.x < 0.6)
    #expect(layout.fraction(scanout: 2, x: 0.5, y: 0.5) == nil)
    let center = try #require(layout.locate(CGPoint(x: 720, y: 600)))
    #expect(center.scanout == 0 && center.x == 0.5 && center.y == 0.5)
    let next = try #require(layout.locate(CGPoint(x: 1920, y: 300)))
    #expect(next.scanout == 1 && next.x == 0.5 && next.y == 0.25)
    #expect(layout.locate(CGPoint(x: 1440, y: 600))?.scanout == 1)
    #expect(layout.locate(CGPoint(x: 2400, y: 600)) == nil)
}

@Test func pointerLayoutRejectsIncompleteOrInvalidSnapshots() {
    #expect(PointerLayout([]) == nil)
    #expect(PointerLayout(left)?.matches([0]) == true)
    #expect(PointerLayout(left)?.rect(scanout: 0) == CGRect(x: 0, y: 150, width: 1440, height: 900))
    #expect(PointerLayout(left + left) == nil)
    #expect(PointerLayout(left)?.fraction(scanout: 0, x: 1, y: 0.5) == CGPoint(x: 1, y: 0.5))
    #expect(PointerLayout(left + right.dropLast()) == nil)
    #expect(PointerLayout(left + ["1", "1440", "0", "0", "1200"]) == nil)
}

@Test func pointerLayoutNormalizesNegativeOriginsAndMatchesCurrentScanouts() throws {
    let layout = try #require(PointerLayout(["1", "-960", "-1200", "960", "1200", "2", "0", "-1050", "1440", "900"]))
    #expect(layout.matches([2, 1]))
    #expect(!layout.matches([0, 1]))
    #expect(!layout.matches([1]))
    #expect(layout.fraction(scanout: 1, x: 0.5, y: 0.25) == CGPoint(x: 0.2, y: 0.25))
    #expect(layout.fraction(scanout: 2, x: 0.5, y: 0.5) == CGPoint(x: 0.7, y: 0.5))
    let one = try #require(layout.locate(CGPoint(x: -480, y: -600)))
    #expect(one.scanout == 1 && one.x == 0.5 && one.y == 0.5)
    let two = try #require(layout.locate(CGPoint(x: 720, y: -600)))
    #expect(two.scanout == 2 && two.x == 0.5 && two.y == 0.5)
}

@Test @MainActor func pointerHandoffOnlyUsesDesktopCoordinatesWhenSupplied() throws {
    let layout = try #require(PointerLayout(left + right))
    var events: [Proto.Event] = []
    let input = InputTranslator(scanout: 1) { device, batch in
        #expect(device == Proto.pointer(1))
        events += batch
    }
    let rect = CGRect(x: 20, y: 40, width: 100, height: 200)
    let point = CGPoint(x: 70, y: 190) // (0.5, 0.25) with y flipped.
    input.move(to: point, in: rect, layout: layout)
    #expect(events.filter { $0.type == Evdev.abs }.map(\.value) == [26214, 8192])
    events = []
    input.move(to: point, in: rect)
    #expect(events.filter { $0.type == Evdev.abs }.map(\.value) == [16384, 8192])
}

@Test @MainActor func repeatedHandoffForcesAnAxisChangeWithoutAnotherReport() {
    var events: [Proto.Event] = []
    let input = InputTranslator(scanout: 0) { _, batch in events = batch }
    let rect = CGRect(x: 0, y: 0, width: 100, height: 80)
    for x in [0, 100] {
        let p = CGPoint(x: x, y: 40)
        input.move(to: p, in: rect, reassert: true)
        let target = x == 0 ? 0 : Int32(Proto.absMax)
        #expect(events.map(\.type) == [Evdev.abs, Evdev.abs, Evdev.abs, Evdev.report.type])
        #expect(events.prefix(3).map(\.code) == [0, 0, 1])
        #expect(events.prefix(3).map(\.value) == [x == 0 ? 1 : target - 1, target, 16384])
    }
}

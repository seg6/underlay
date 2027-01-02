import XCTest
@testable import Underlay

final class TrackpadTests: XCTestCase {
    func testTrackpadSurfaceSelection() {
        let strip = TrackpadSurface.Surface(builtIn: true, trackpad: false, size: (23212, 810))
        let pad = TrackpadSurface.Surface(builtIn: true, trackpad: true, size: (12740, 7759))
        let external = TrackpadSurface.Surface(builtIn: false, trackpad: true, size: (16000, 11400))
        let unknown = TrackpadSurface.Surface(builtIn: false, trackpad: false, size: (10000, 6000))
        XCTAssertEqual(TrackpadSurface.preferred([strip, pad])?.size.height, 7759)
        XCTAssertEqual(TrackpadSurface.preferred([pad, strip])?.size.width, 12740)
        XCTAssertEqual(TrackpadSurface.preferred([external, strip, pad])?.size.width, 12740)
        XCTAssertEqual(TrackpadSurface.preferred([strip, external])?.size.width, 16000)
        XCTAssertEqual(TrackpadSurface.preferred([unknown, strip])?.size.width, 23212)
        XCTAssertEqual(TrackpadSurface.preferred([unknown])?.size.width, 10000)
        XCTAssertNil(TrackpadSurface.preferred([]))
    }

    func testRawReaderSelection() {
        func pick(_ names: [String]) -> String? {
            Multitouch.reader(names, builtIn: { $0 != "external" },
                              trackpad: { $0 == "pad" || $0 == "external" })
        }
        XCTAssertEqual(pick(["strip", "pad"]), "pad")
        XCTAssertEqual(pick(["external", "pad", "strip"]), "pad")
        XCTAssertEqual(pick(["external", "unknown"]), "unknown")
        XCTAssertEqual(pick(["unknown"]), "unknown")
        XCTAssertNil(pick(["unknown", "strip"]))
        XCTAssertNil(pick(["external"]))
        XCTAssertNil(pick([]))
    }

    func testThumbAndFingerNeverShareSlotWithinReport() {
        var events: [Proto.Event] = []
        let pad = TrackpadInput(size: (12740, 7759)) { events += $0 }
        pad.enable(true)
        let thumb = Contact(id: 1, x: 0.16, y: 0.13, major: 9, minor: 9)
        let finger = Contact(id: 2, x: 0.39, y: 0.59, major: 9, minor: 9)
        pad.updateAppKit([thumb])
        pad.pressure(stage: 1)
        for contact in [finger, thumb, finger] {
            events.removeAll()
            pad.updateAppKit([contact])
            let slots = events.filter { $0.code == Evdev.absMtSlot }.map(\.value)
            let ids = events.filter { $0.code == Evdev.absMtTrackingID }.map(\.value)
            XCTAssertEqual(slots.count, 2)
            XCTAssertEqual(Set(slots).count, 2)
            XCTAssertEqual(ids.first, -1)
            XCTAssertTrue(ids.last.map { $0 >= 0 } == true)
            XCTAssertTrue(pad.buttonDown)
            XCTAssertFalse(events.contains { $0.code == Evdev.btnTouch })
        }
    }

    func testReconnectLiftsContactsAndButtonUntilRawInputReturns() {
        var events: [Proto.Event] = []
        let trackpad = TrackpadInput(size: (12000, 8000)) { events += $0 }
        let finger = Contact(id: 1, x: 0.5, y: 0.5, major: 10, minor: 8)
        trackpad.enable(true)
        trackpad.updateRaw([finger])
        trackpad.pressure(stage: 1)
        XCTAssertTrue(trackpad.active)
        events.removeAll()

        var replacement: (([Contact]) -> Void)?
        trackpad.connect(open: { receive in
            replacement = receive
            return nil
        }, schedule: { _, _ in })
        XCTAssertFalse(trackpad.active)
        XCTAssertFalse(trackpad.raw)
        XCTAssertTrue(events.contains { $0.code == Evdev.absMtTrackingID && $0.value == -1 })
        XCTAssertTrue(events.contains { $0.code == Evdev.btnLeft && $0.value == 0 })
        XCTAssertTrue(events.contains { $0.code == Evdev.btnTouch && $0.value == 0 })

        XCTAssertFalse(trackpad.representsMotion())
        trackpad.updateAppKit([finger])
        XCTAssertTrue(trackpad.active)
        XCTAssertFalse(trackpad.raw)
        trackpad.updateAppKit([])

        events.removeAll()
        replacement?([finger])
        XCTAssertTrue(trackpad.active)
        XCTAssertTrue(trackpad.raw)
        XCTAssertTrue(events.contains { $0.code == Evdev.absMtTrackingID && $0.value >= 0 })
    }

    func testWakeRetriesAreBoundedAndPreserveFallbackGestures() {
        let pad = TrackpadInput(size: (12000, 8000)) { _ in }
        pad.enable(true)
        var retry: (() -> Void)?
        var attempts = 0
        func reconnect() {
            pad.connect(open: { _ in attempts += 1; return nil },
                        schedule: { _, work in retry = work })
        }
        reconnect()
        let staleRetry = retry
        reconnect()
        staleRetry?()
        XCTAssertEqual(attempts, 2)

        pad.updateAppKit([Contact(id: 1, x: 0.5, y: 0.5, major: 10, minor: 8)])
        for _ in 0..<3 {
            let next = retry
            retry = nil
            next?()
            XCTAssertTrue(pad.active)
        }
        XCTAssertEqual(attempts, 5)
        XCTAssertNil(retry)
    }
}

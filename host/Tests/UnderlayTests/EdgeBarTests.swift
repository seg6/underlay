import AppKit
import Testing
@testable import Underlay

@Test func toolbarRequiresContinuousUpwardMotionAtTheEdge() {
    var push = EdgePush()
    #expect(push.update(atTop: true, dx: 0, dy: -140, now: 0) == false)
    #expect(push.update(atTop: true, dx: 0, dy: -50, now: 1) == false)
    #expect(push.update(atTop: false, dx: 0, dy: -50, now: 1.08) == false)
    #expect(push.update(atTop: true, dx: 0, dy: -40, now: 1.11) == false)
    #expect(push.update(atTop: true, dx: 0, dy: -40, now: 1.18) == false)
    #expect(push.update(atTop: true, dx: 0, dy: -40, now: 1.25) == true)
}

@Test func toolbarDismissesOutsideTheControlsAndExpiresAtTheEdge() {
    let pill = NSRect(x: 200, y: 700, width: 500, height: 46)
    let top = NSPoint(x: 450, y: 780)
    var hover = EdgeHover(pill: pill, shown: 0)
    #expect(hover.dismiss(at: top, now: 0.5) == false)
    #expect(hover.dismiss(at: top, now: 1.3) == true)
    hover = EdgeHover(pill: pill, shown: 0)
    #expect(hover.dismiss(at: NSPoint(x: 450, y: 720), now: 0.3) == false)
    #expect(hover.dismiss(at: NSPoint(x: 350, y: 720), now: 4) == false)
    #expect(hover.dismiss(at: top, now: 4.1) == false)
    #expect(hover.dismiss(at: top, now: 4.24) == true)
    hover = EdgeHover(pill: pill, shown: 0)
    let outside = NSPoint(x: 50, y: 680)
    #expect(hover.dismiss(at: outside, now: 0.1) == false)
    #expect(hover.dismiss(at: outside, now: 0.24) == true)
}

@Test @MainActor func dragSignalsBlockPointerHandoffIndependently() {
    let pad = TrackpadInput(size: (14000, 8000)) { _ in }
    let mouse = MouseInput { _ in }
    let capture = PointerCapture(trackpad: pad, mouse: mouse, mouseMac: MouseInput { _ in })
    for event in [NSEvent.EventType.leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
        #expect(capture.dragging(event, buttons: 0))
    }
    #expect(capture.dragging(.mouseMoved, buttons: 2))
    pad.enable(true)
    pad.pressure(stage: 1)
    #expect(capture.dragging(.mouseMoved, buttons: 0))
    pad.pressure(stage: 0)
    mouse.button(Evdev.btnLeft, down: true)
    #expect(capture.dragging(.mouseMoved, buttons: 0))
    mouse.releaseAll()
    #expect(!capture.dragging(.mouseMoved, buttons: 0))
}

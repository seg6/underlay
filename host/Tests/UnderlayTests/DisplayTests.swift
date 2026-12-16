import AppKit
import Testing
@testable import Underlay

@Test func scaledExternalDisplay() {
    let source = ScreenMode(width: 6400, height: 3600, hz: 60, widthMM: 940, heightMM: 530)
    let panel = CGSize(width: 3840, height: 2160)
    #expect(source.capped(to: panel).arg == "3840x2160@60/940x530")
    #expect(source.capped(to: .zero) == source)
    #expect(source.capped(to: CGSize(width: 7680, height: 4320)) == source)
    let portrait = ScreenMode(width: 3600, height: 6400, hz: 120, widthMM: 530, heightMM: 940)
    #expect(portrait.capped(to: panel).arg == "2160x3840@120/530x940")
    let wide = ScreenMode(width: 5120, height: 2160, hz: 100, widthMM: 0, heightMM: 0)
    #expect(wide.capped(to: panel).arg == "3840x1620@100")
}

@Test func notchInsetPreservesPanelCapAndRefreshRate() {
    let source = ScreenMode(width: 6400, height: 3600, hz: 30, widthMM: 940, heightMM: 530)
    let capped = source.capped(to: CGSize(width: 3840, height: 2160))
    let cropped = capped.belowNotch(30, screenHeight: 1800)
    #expect(cropped.arg == "3840x2124@30/940x521")
    #expect(cropped.topInset == 30)
    #expect(capped.belowNotch(0, screenHeight: 1800) == capped)
    #expect(capped.belowNotch(-1, screenHeight: 1800) == capped)
    #expect(capped.belowNotch(1800, screenHeight: 1800) == capped)
    let builtIn = ScreenMode(width: 3024, height: 1964, hz: 120, widthMM: 302, heightMM: 196)
    #expect(builtIn.belowNotch(32, screenHeight: 982).arg == "3024x1900@120/302x190")
}

@Test func topEdgeLookupUsesTheWindowNotTheView() {
    // A covering window on a notched display: its view stops 32 pt below
    // the window's top, so the point beyond the top is above the window.
    // On a display placed away from the origin: the point is 3 above the
    // window's top, not 3 above the view's.
    let window = NSRect(x: 1280, y: -182, width: 1512, height: 982)
    let view = NSRect(x: 1280, y: -182, width: 1512, height: 950)
    let beyond = Screens.beyondTop(of: window, x: 2036)
    #expect(beyond == NSPoint(x: 2036, y: 803))
    #expect(!window.insetBy(dx: -0.5, dy: -0.5).contains(beyond))
    #expect(view.maxY + 3 < window.maxY)
}

@Test func notchChoiceIsKeptPerDisplay() {
    let defaults = UserDefaults.standard
    let saved = defaults.object(forKey: "displays")
    defer { saved.map { defaults.set($0, forKey: "displays") } ?? defaults.removeObject(forKey: "displays") }
    defaults.removeObject(forKey: "displays")
    #expect(Screens.hiddenNotches.isEmpty)
    Screens.setHideNotch(true, of: "A")
    #expect(Screens.hiddenNotches == ["A"])
    Screens.setHideNotch(true, of: "B")
    Screens.setHideNotch(false, of: "A")
    #expect(Screens.hiddenNotches == ["B"])
}

@Test @MainActor func wakeResetsTrackpad() {
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000)) { events += $0 }
    let finger = Contact(id: 1, x: 0.6, y: 0.5, major: 6, minor: 4)
    pad.enable(true)
    pad.updateRaw([finger])
    pad.pressure(stage: 1)
    #expect(pad.active && pad.raw)
    events = []
    pad.resetAfterWake()
    #expect(!pad.active && !pad.raw)
    #expect(events.contains { $0.code == Evdev.absMtTrackingID && $0.value == -1 })
    #expect(events.contains { $0.code == Evdev.btnLeft && $0.value == 0 })
    pad.updateRaw([])
    #expect(!pad.raw)
    pad.updateRaw([finger])
    #expect(pad.active && pad.raw)
}

@Test @MainActor func rebootCanReuseGeneration() {
    var reports = [Data]()
    let pacer = Pacer(scanout: 0, view: testScreenView()) { reports.append($0) }
    defer { pacer.stop() }
    let times = Stutter.Times(released: 0, why: 0, flush: 1, received: 2, applied: 3)
    for seq: UInt64 in [50, 1] {
        pacer.newSurfaces()
        pacer.reportFrame(vsync: 4, period: 8_333_333)
        pacer.applied(generation: 1, index: 0, seq: seq, times: times)
        pacer.reportFrame(vsync: 5, period: 8_333_333)
        pacer.reportFrame(vsync: 6, period: 8_333_333)
    }
    #expect(reports.count == 2)
    #expect(pacer.meter.frames.map(\.seq) == [50, 1])
}

@Test func externalSlotSurvivesMacOwnershipAndHotplug() {
    // A is temporarily assigned to macOS. B must not steal its output.
    let first = Screens.assignSlots(["B", "built-in"], remembered: ["A": (1, 100)])
    #expect(first == ["built-in": 0, "B": 2])
    let next = Screens.assignSlots(["B", "A"], remembered: ["A": (1, 100), "B": (2, 100)])
    #expect(next == ["A": 1, "B": 2])
    let full = Dictionary(uniqueKeysWithValues: (1..<Screens.count).map { ("display-\($0)", (Optional($0), Double($0))) })
    // The oldest slot still in use wins over every new claim.
    let recycled = Screens.assignSlots(["new", "display-1"], remembered: full)
    #expect(recycled == ["new": 2, "display-1": 1])
}

@Test @MainActor func mouseUpWhileTouchingTrackpad() throws {
    var events = [Proto.Event]()
    let mouse = MouseInput { events += $0 }
    let pad = TrackpadInput(size: (14000, 8000)) { _ in }
    let capture = PointerCapture(trackpad: pad, mouse: mouse)
    pad.enable(true)
    mouse.button(Evdev.btnLeft, down: true)
    pad.updateRaw([Contact(id: 1, x: 0.6, y: 0.5, major: 6, minor: 4)])
    let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                                            clickCount: 1, pressure: 0))
    capture.button(up, down: false)
    #expect(events.filter { $0.code == Evdev.btnLeft }.map(\.value) == [1, 0])
}

@MainActor private func testScreenView() -> ScreenView {
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in })
    return ScreenView(frame: .zero, input: InputTranslator(scanout: 0) { _, _ in }, capture: capture)
}

@Test @MainActor func hiddenDisplayRetainsRefreshRate() {
    let view = testScreenView()
    var changes = 0
    view.onRateChange = { changes += 1 }
    for hz in [120, 60, 30, 144, 240] {
        view.setRefreshRate(hz)
        view.setRefreshRate(hz)
        view.setRefreshRate(0)
        #expect(view.preferredRate.preferred == Float(hz))
        #expect(view.preferredRate.minimum == Float(hz))
        #expect(view.preferredRate.maximum == Float(hz))
    }
    #expect(changes == 5)
}

@Test func scaledExternalDisplayWithoutNativeFlag() {
    let logical = CGSize(width: 3200, height: 1800)
    let panel = CGSize(width: 3840, height: 2160)
    let backing = CGSize(width: 6400, height: 3600)
    let scaled = PanelTiming(pixels: backing, points: logical, native: false)
    let fallback = PanelTiming(pixels: panel, points: panel, native: false)
    let low = CGSize(width: 1920, height: 1080)
    let compatibility = PanelTiming(pixels: low, points: low, native: false)
    let modes = [scaled, compatibility, fallback]
    #expect(PanelTiming.panel(in: modes, desktop: logical) == panel)
    #expect(PanelTiming.panel(in: modes, desktop: CGSize(width: 1800, height: 3200)) == panel)
    #expect(PanelTiming.panel(in: [scaled, compatibility], desktop: logical) == nil)
    #expect(PanelTiming.panel(in: [], desktop: logical) == nil)
    let known = PanelTiming(pixels: logical, points: logical, native: true)
    #expect(PanelTiming.panel(in: modes + [known], desktop: logical) == logical)
}

@Test @MainActor func scaledExternalCursorMatchesScanoutAndLetterboxing() throws {
    let view = testScreenView()
    view.frame.size = CGSize(width: 3200, height: 1800)
    view.tiles.configure(width: 3840, height: 2160)
    let image = try #require(CGContext(data: nil, width: 48, height: 36, bitsPerComponent: 8,
                                       bytesPerRow: 192, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    view.setCursor((image, CGPoint(x: 12, y: 6)))
    #expect(view.cursor?.image.size == CGSize(width: 40, height: 30))
    #expect(view.cursor?.hotSpot == CGPoint(x: 10, y: 5))
    view.frame.size = CGSize(width: 1920, height: 1200)
    view.layout()
    #expect(view.cursor?.image.size == CGSize(width: 24, height: 18))
    #expect(view.cursor?.hotSpot == CGPoint(x: 6, y: 3))
    view.setCursor(nil)
    #expect(view.cursor == nil)
}

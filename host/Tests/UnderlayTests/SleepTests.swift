import AppKit
import Testing
@testable import Underlay

@Test func linuxSuspendSurvivesMacSleep() {
    let watch = SleepWatch()
    var pauses = 0, wakes = 0
    watch.onPause = { pauses += 1 }
    watch.onWake = { wakes += 1 }
    watch.guestSuspended()
    watch.guestSuspended()
    #expect(pauses == 1)
    #expect(!watch.macWillSleep())
    watch.macWoke()
    #expect(watch.paused && wakes == 0)
    watch.resume()
    watch.resume()
    #expect(!watch.paused && wakes == 1)
}

@Test func explicitPauseSurvivesLateConfirmation() {
    let watch = SleepWatch()
    var wakes = 0
    watch.onWake = { wakes += 1 }
    #expect(watch.pause())
    #expect(!watch.pause())
    watch.guestSuspended()
    #expect(watch.paused && wakes == 0)
    watch.resume()
    #expect(wakes == 1)
    #expect(watch.pause())
    watch.resume()
    watch.guestSuspended()
    #expect(!watch.paused && wakes == 3)
    watch.guestSuspended()
    #expect(watch.paused)
}

@Test func macSleepAndRestartDoNotLeaveLinuxParked() {
    let watch = SleepWatch()
    var wakes = 0
    watch.onWake = { wakes += 1 }
    #expect(watch.macWillSleep())
    watch.guestSuspended()
    #expect(!watch.paused && wakes == 0)
    watch.macWoke()
    #expect(wakes == 1)
    #expect(watch.macWillSleep())
    watch.macWoke()
    watch.guestSuspended()
    #expect(!watch.paused && wakes == 3)
    #expect(watch.pause())
    watch.reset()
    #expect(!watch.paused)
    watch.guestSuspended()
    #expect(watch.paused)
}

@Test @MainActor func closingGuestWindowPreservesDisplayAndApp() {
    let application = NSApplication.shared
    guard let screen = NSScreen.main else { return }
    let app = App(options: Options())
    #expect(!app.applicationShouldTerminateAfterLastWindowClosed(application))
    let input = InputTranslator(scanout: 0) { _, _ in }
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in }, mouseMac: MouseInput { _ in })
    let window = ScreenWindow(screen: screen, input: input, capture: capture, covering: false)
    var closes = 0
    window.onUserClose = { closes += 1 }
    #expect(!window.windowShouldClose(window))
    #expect(closes == 1)
    window.close()
    #expect(closes == 1)
}

@Test @MainActor func parkedDesktopCannotCapturePresentationChanges() {
    _ = NSApplication.shared
    let app = App(options: Options())
    app.launched = true
    app.parked = true
    #expect(!app.guestVisible)
    app.away = true
    app.away = false
    #expect(!app.guestVisible)
    app.parked = false
    #expect(app.guestVisible)
    #expect(app.sleep.pause())
    #expect(!app.guestVisible)
    app.sleep.macWoke()
    #expect(!app.guestVisible)
    app.sleep.resume()
    #expect(app.guestVisible)
}

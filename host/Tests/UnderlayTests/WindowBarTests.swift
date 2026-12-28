import AppKit
import Testing
@testable import Underlay

@Test @MainActor func guestAllowsSpaceSwitchingUntilCapture() {
    let waiting: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]
    #expect(App.guestPresentation(captured: false) == waiting)
    #expect(App.guestPresentation(captured: true) == waiting.union(.disableProcessSwitching))
}

@Test @MainActor func windowBarPreservesGuestInputAndControls() throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.main else { return }
    let input = InputTranslator(scanout: 0) { _, _ in }
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in })
    let win = ScreenWindow(screen: screen, input: input, capture: capture, covering: false)
    defer { win.close() }
    var machine = Machine(id: "test", name: String(repeating: "Linux ", count: 10))
    machine.desktop = "plasma"
    var actions = [WindowBar.Action]()
    win.installBar(on: screen, machine: machine) { actions.append($0) }
    let toolbar = try #require(win.toolbar)
    #expect(win.title == machine.name)
    #expect(win.contentView === win.view)
    #expect(win.firstResponder === win.view)
    #expect(win.contentAspectRatio == screen.frame.size)
    for width: CGFloat in [460, 900] {
        win.setContentSize(NSSize(width: width, height: width * screen.frame.height / screen.frame.width))
        win.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: win))
        win.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(abs(win.view.bounds.width - width) < 1)
        #expect(win.contentLayoutRect.size == win.view.bounds.size)
        #expect(win.firstResponder === win.view)
    }
    for item in toolbar.items where WindowBar.Action(rawValue: item.itemIdentifier.rawValue) != nil {
        let selector = try #require(item.action)
        #expect(NSApp.sendAction(selector, to: item.target, from: item))
    }
    #expect(actions == [.library, .sharing, .resources, .enterFullScreen])
    let covering = ScreenWindow(screen: screen, input: input, capture: capture, covering: true)
    defer { covering.close() }
    covering.installBar(on: screen, machine: machine) { _ in }
    #expect(covering.toolbar == nil)
    #expect(covering.frame == screen.frame)
}

@Test(arguments: [CGFloat(0), CGFloat(32)]) @MainActor
func guestPresentationRoundTripKeepsLiveViewAndPlacement(_ topInset: CGFloat) throws {
    _ = NSApplication.shared
    guard let screen = NSScreen.main else { return }
    let input = InputTranslator(scanout: 0) { _, _ in }
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in })
    let win = ScreenWindow(screen: screen, input: input, capture: capture, covering: true)
    defer { win.close() }
    let original = win.view
    let machine = Machine(id: UUID().uuidString, name: "Linux")
    win.setCovering(false, on: screen, machine: machine) { _ in }
    let autosave = win.frameAutosaveName
    #expect(!autosave.isEmpty)
    defer {
        win.setFrameAutosaveName("")
        NSWindow.removeFrame(usingName: autosave)
    }
    win.setContentSize(NSSize(width: 520, height: floor(520 * screen.frame.height / screen.frame.width)))
    win.center()
    let frame = win.frame
    for _ in 0..<3 {
        win.setCovering(true, on: screen, machine: machine, topInset: topInset) { _ in }
        #expect(win.frameAutosaveName.isEmpty)
        #expect(win.toolbar == nil)
        #expect(win.frame == screen.frame)
        #expect(win.view === original)
        #expect(original.frame == NSRect(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height - topInset))
        if topInset > 0 {
            let content = try #require(win.contentView)
            #expect(content.hitTest(NSPoint(x: 10, y: screen.frame.height - 1)) === original)
            #expect(content.hitTest(NSPoint(x: 10, y: 10)) === original)
            #expect(content.hitTest(NSPoint(x: -1, y: 10)) == nil)
        } else {
            #expect(win.contentView === original)
        }
        #expect(win.collectionBehavior.contains(.moveToActiveSpace))
        #expect(!win.styleMask.contains(.titled))
        #expect(win.level.rawValue > NSWindow.Level.mainMenu.rawValue)
        win.setCovering(false, on: screen, machine: machine) { _ in }
        #expect(win.frameAutosaveName == autosave)
        #expect(win.level == .normal)
        #expect(win.styleMask.contains(.resizable))
        #expect(!win.collectionBehavior.contains(.moveToActiveSpace))
        #expect(win.contentView === original)
        #expect(win.firstResponder === original)
        #expect(abs(win.frame.width - frame.width) <= 1)
        #expect(abs(win.frame.height - frame.height) <= 1)
        #expect(win.toolbar?.items.last?.itemIdentifier.rawValue == GuestAction.enterFullScreen.rawValue)
    }
}


@Test @MainActor func presentationActionAndShortcutMatchBothModes() {
    #expect(GuestAction.presentation(windowed: true) == .enterFullScreen)
    #expect(GuestAction.presentation(windowed: false) == .exitFullScreen)
    #expect(GuestShortcut.navigation.contains(.window))
    for action in [GuestAction.enterFullScreen, .exitFullScreen] {
        #expect(action.help.contains("⌃⌥⌘W"))
        #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil)
    }
}

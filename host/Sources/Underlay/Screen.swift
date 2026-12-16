// One full-screen window per display, showing one scanout and taking the
// input meant for it.
import AppKit

final class ScreenView: NSView {
    let input: InputTranslator
    let capture: PointerCapture
    /// A hidden view may have no window.screen. Remember the panel's
    /// requested rate across ordering out, reattachment and sleep.
    private(set) var preferredRate: CAFrameRateRange = .default
    var onRateChange: (() -> Void)?

    func setRefreshRate(_ hz: Int) {
        guard hz > 0, Float(hz) != preferredRate.preferred else { return }
        let fps = Float(hz)
        preferredRate = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        onRateChange?()
    }

    /// The guest's cursor, drawn while the guest owns the pointer.
    let overlay = CursorOverlay()
    /// The guest's screen.
    let tiles = Tiles()
    /// Frame rate and stutter, on request.
    let hud = StutterHUD()
    /// A cursor of transparent pixels. An image with a size and no pixels
    /// can come out as the arrow.
    private let blank: NSCursor = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 16, height: 16)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: .zero)
    }()

    init(frame: NSRect, input: InputTranslator, capture: PointerCapture) {
        self.input = input
        self.capture = capture
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer!.backgroundColor = NSColor.black.cgColor
        layer!.isOpaque = true
        layer!.addSublayer(tiles.layer)
        layer!.addSublayer(overlay.layer)
        layer!.addSublayer(hud.layer)
        layerContentsRedrawPolicy = .never
        // The trackpad's touches, for the guest's touchpad. Resting ones
        // (a palm, a thumb waiting to click) macOS keeps to itself.
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Motion while the guest has the pointer, as the event gives it.
    var onCapturedMotion: ((CGFloat, CGFloat, Bool) -> Void)?
    /// The Mac's pointer came onto the view, at this point of it.
    var onEntered: ((NSPoint) -> Void)?

    // Told also while another app is active (the tracking area below):
    // with a display of macOS's beside this one, the pointer coming over
    // is what makes the app active.
    override func mouseEntered(with e: NSEvent) { onEntered?(convert(e.locationInWindow, from: nil)) }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The guest's cursor as the host's, while macOS has the pointer: it
    /// follows the mouse with no frame of delay. Hidden while the guest
    /// draws its own or has none.
    private(set) var cursor: NSCursor?
    private var cursorShape: (image: CGImage, hot: CGPoint)?
    private var cursorScale: CGFloat = 0

    /// Sets the guest's cursor from its pixels, which are the scanout's.
    func setCursor(_ c: (image: CGImage, hot: CGPoint)?) {
        cursorShape = c
        cursorScale = 0
        if c == nil {
            cursor = nil
            refreshCursor()
        } else {
            fitCursor()
        }
    }

    private func fitCursor() {
        guard let c = cursorShape else { return }
        let scale = tiles.pointsPerPixel(in: bounds) ?? 1 / (window?.backingScaleFactor ?? 2)
        guard scale != cursorScale else { return }
        cursorScale = scale
        let size = NSSize(width: CGFloat(c.image.width) * scale, height: CGFloat(c.image.height) * scale)
        cursor = NSCursor(image: NSImage(cgImage: c.image, size: size),
                          hotSpot: NSPoint(x: c.hot.x * scale, y: c.hot.y * scale))
        refreshCursor()
    }

    /// Shows the cursor for who has the pointer now. Hiding the Mac's
    /// cursor is not enough on its own: macOS shows it again when the app
    /// leaves the front, so after a trip to macOS the count of hides can be
    /// short and the parked cursor would show.
    func refreshCursor() {
        window?.invalidateCursorRects(for: self)
        // The parked cursor does not move, so no cursor update would come.
        if capture.on {
            blank.set()
        } else if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
            shownCursor.set()
        }
    }

    /// While the guest has the pointer the Mac's cursor waits, parked, and
    /// the overlay draws the guest's: a cursor set then would show at the
    /// parking place, so it is the blank one.
    private var shownCursor: NSCursor { capture.on ? blank : cursor ?? blank }

    override func resetCursorRects() { addCursorRect(bounds, cursor: shownCursor) }

    override func cursorUpdate(with event: NSEvent) { shownCursor.set() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func layout() {
        super.layout()
        tiles.relayout()
        overlay.relayout()
        fitCursor()
        hud.place(in: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    private func move(_ e: NSEvent) {
        if capture.on {
            // macOS can drop a cursor set while the app was coming to the
            // front, and the parked cursor never moves to ask again.
            if NSCursor.current != blank { blank.set() }
            capture.moved(e)
            onCapturedMotion?(e.deltaX, e.deltaY, capture.dragging(e.type, buttons: NSEvent.pressedMouseButtons))
        } else {
            input.move(to: convert(e.locationInWindow, from: nil), in: tiles.rect(in: bounds))
        }
    }

    private func button(_ e: NSEvent, down: Bool) {
        if capture.on {
            capture.button(e, down: down)
        } else {
            if down { move(e) }
            input.button(e, down: down)
        }
    }

    override func keyDown(with e: NSEvent) { input.key(e, down: true) }
    override func keyUp(with e: NSEvent) { input.key(e, down: false) }
    override func flagsChanged(with e: NSEvent) { input.flagsChanged(e) }
    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) { button(e, down: true) }
    override func mouseUp(with e: NSEvent) { button(e, down: false) }
    override func rightMouseDown(with e: NSEvent) { button(e, down: true) }
    override func rightMouseUp(with e: NSEvent) { button(e, down: false) }
    override func otherMouseDown(with e: NSEvent) { button(e, down: true) }
    override func otherMouseUp(with e: NSEvent) { button(e, down: false) }
    override func scrollWheel(with e: NSEvent) {
        if capture.on { capture.scroll(e) } else { input.scroll(e) }
    }

    override func touchesBegan(with e: NSEvent) { if capture.on { capture.touches(e, in: self) } }
    override func touchesMoved(with e: NSEvent) { if capture.on { capture.touches(e, in: self) } }
    override func touchesEnded(with e: NSEvent) { if capture.on { capture.touches(e, in: self) } }
    override func touchesCancelled(with e: NSEvent) { if capture.on { capture.touches(e, in: self) } }
    override func pressureChange(with e: NSEvent) { if capture.on { capture.pressure(e) } }

    // Key equivalents (Cmd+…) belong to the guest, not to a menu.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        input.key(e, down: true)
        return true
    }
}

/// A visible window can still belong to the desktop where it was hidden.
/// Only an explicit return to Linux should move covering windows between
/// Spaces. Leaving them on every Space would cover unrelated desktops.
@MainActor protocol GuestSpaceWindow: AnyObject {
    var isOnActiveSpace: Bool { get }
    var isVisible: Bool { get }
    var occlusionState: NSWindow.OcclusionState { get }
    func orderOut(_ sender: Any?)
    func orderFront(_ sender: Any?)
    func makeKeyAndOrderFront(_ sender: Any?)
}

extension GuestSpaceWindow {
    // AppKit can assign key status before the window reaches this Space.
    @preconcurrency @MainActor var presentedOnCurrentDesktop: Bool {
        isVisible && isOnActiveSpace && occlusionState.contains(.visible)
    }
}

@preconcurrency @MainActor enum GuestSpace {
    static func restore<Window: GuestSpaceWindow>(_ windows: [Window], focus: Window) {
        // AppKit moves a .moveToActiveSpace window as it becomes key.
        // Reorder stale windows even if one still reports itself as key.
        // Restore the intended input display last.
        for window in windows where window !== focus {
            if window.isOnActiveSpace {
                window.orderFront(nil)
            } else {
                window.orderOut(nil)
                window.makeKeyAndOrderFront(nil)
            }
        }
        if !focus.isOnActiveSpace { focus.orderOut(nil) }
        focus.makeKeyAndOrderFront(nil)
    }
}

/// The captured pointer parks in the notch. Forward strip clicks and
/// trackpad presses to Linux even though its view stops below the strip.
private final class BelowNotch: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? subviews.first : nil
    }
}

final class ScreenWindow: NSWindow, NSWindowDelegate, GuestSpaceWindow {
    let view: ScreenView
    private var bar: WindowBar?
    private var windowedPlacement: (frame: NSRect, display: String)?
    private static let titledStyle: NSWindow.StyleMask = [.titled, .resizable, .closable, .miniaturizable]

    /// Keep the view and its live scanout, cursor, input translator and HUD.
    /// The covering frame must never become the saved window position.
    func setCovering(_ covering: Bool, on screen: NSScreen, machine: Machine?, topInset: CGFloat = 0,
                     action: @escaping (GuestAction) -> Void) {
        guard styleMask.contains(.titled) == covering else { return }
        view.input.releaseAll()
        if isMiniaturized { deminiaturize(nil) }
        if covering {
            windowedPlacement = (frame, Screens.key(self.screen ?? screen))
            if !frameAutosaveName.isEmpty {
                saveFrame(usingName: frameAutosaveName)
                setFrameAutosaveName("")
            }
            toolbar = nil
            bar = nil
            styleMask = .borderless
            configureCovering()
            cover(screen, topInset: topInset)
        } else {
            level = .normal
            collectionBehavior = [.fullScreenNone]
            styleMask = Self.titledStyle
            hasShadow = true
            installBar(on: screen, machine: machine, action: action)
        }
        makeFirstResponder(view)
        view.refreshCursor()
    }

    private func configureCovering() {
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        // GuestSpace.restore orders each off-Space scanout back in.
        collectionBehavior = [.fullScreenNone, .ignoresCycle, .stationary, .moveToActiveSpace]
        hasShadow = false
    }

    func installBar(on screen: NSScreen, machine: Machine?, action: @escaping (WindowBar.Action) -> Void) {
        guard styleMask.contains(.titled) else { return }
        let desktop = machine?.desktop.flatMap(Desktop.init(name:))
        let detail = desktop.flatMap { $0 == .none ? nil : $0.title }
        let logo = machine.flatMap { DistroMark.logo($0.distro ?? "linux") }
        bar = WindowBar(window: self, name: machine?.name ?? "Linux", desktop: detail,
                        logo: logo, managed: machine != nil, action: action)
        // Each scanout remembers its window independently of fullscreen.
        cover(screen)
        let key = machine.map { "Guest-\($0.id)-\(Screens.key(screen))" }
        defer { if let key { setFrameAutosaveName(key) } }
        let initial = frame
        let chrome = frame.height - contentRect(forFrameRect: frame).height
        let saved: NSRect
        let destination: NSScreen
        if let placement = windowedPlacement {
            saved = placement.frame
            destination = NSScreen.screens.first { Screens.key($0) == placement.display } ?? screen
        } else if let key, setFrameUsingName(key, force: true) {
            saved = frame
            destination = self.screen ?? screen
        } else {
            return
        }
        let restored = WindowPlacement.guest(saved, in: destination.visibleFrame, aspect: screen.frame.size, chrome: chrome)
        setFrame(restored ?? initial, display: true)
    }

    func windowDidResize(_ notification: Notification) {
        bar?.resize(to: frame.width)
    }

    // Switching to a sheet or another scanout can take the key window
    // away without the app itself resigning active.
    func windowDidResignKey(_ notification: Notification) {
        view.input.releaseAll()
    }

    // User close keeps the scanout alive. Programmatic close() during
    // display removal bypasses this delegate method.
    var onUserClose: (() -> Void)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let onUserClose else { return true }
        onUserClose()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        view.input.releaseAll()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let bar, bar.managed else { return }
        let name = Machines.current.name
        if title != name {
            title = name
            bar.rename(name)
        }
    }

    /// Covering windows take the whole panel, the rows beside the notch
    /// included; macOS's own full screen stops below the notch. They sit
    /// above the menu bar, which the app hides while it is active.
    init(screen: NSScreen, input: InputTranslator, capture: PointerCapture, covering: Bool, topInset: CGFloat = 0) {
        view = ScreenView(frame: NSRect(origin: .zero, size: screen.frame.size), input: input, capture: capture)
        super.init(contentRect: screen.frame,
                   styleMask: covering ? [.borderless] : Self.titledStyle,
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        backgroundColor = .black
        contentView = view
        // Keys go to the first responder, which is the window itself until
        // a click makes it the view: the guest's keys must not wait for one.
        initialFirstResponder = view
        makeFirstResponder(view)
        delegate = self
        if covering { configureCovering() }
        else { collectionBehavior = [.fullScreenNone] }
        cover(screen, topInset: topInset)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        // A resizable guest can move between screens without a hotplug.
        // Covering windows follow the explicit assignment in cover().
        if styleMask.contains(.titled), let screen {
            view.setRefreshRate(screen.maximumFramesPerSecond)
        }
    }

    func cover(_ screen: NSScreen, topInset: CGFloat = 0) {
        view.setRefreshRate(screen.maximumFramesPerSecond)
        let inset = styleMask.contains(.titled) ? 0 : topInset
        if inset > 0 {
            if !(contentView is BelowNotch) {
                view.removeFromSuperview()
                let below = BelowNotch(frame: NSRect(origin: .zero, size: screen.frame.size))
                below.addSubview(view)
                contentView = below
            }
            view.autoresizingMask = []
            view.clipsToBounds = true
        } else if contentView !== view {
            view.removeFromSuperview()
            contentView = view
            view.autoresizingMask = [.width, .height]
        }
        guard styleMask.contains(.titled) else {
            setFrame(screen.frame, display: true)
            view.frame = NSRect(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height - inset)
            makeFirstResponder(view)
            return
        }
        let aspect = screen.frame.size
        guard aspect.width > 0, aspect.height > 0 else { return }
        contentAspectRatio = aspect
        let visible = screen.visibleFrame
        let avail = contentRect(forFrameRect: visible).size
        guard avail.width > 0, avail.height > 0 else { return }
        let k = min(avail.width / aspect.width, avail.height / aspect.height)
        let content = NSSize(width: floor(aspect.width * k), height: floor(aspect.height * k))
        let size = frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let origin = NSPoint(x: visible.minX + floor((visible.width - size.width) / 2),
                             y: visible.minY + floor((visible.height - size.height) / 2))
        setFrame(NSRect(origin: origin, size: size), display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Borderless windows are otherwise kept below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        styleMask.contains(.titled) ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

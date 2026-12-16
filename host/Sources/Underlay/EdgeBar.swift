// A bar at the top of the guest's screen: pushed against the middle of
// the top edge, the pointer brings it down, and with it the Mac's own
// cursor, which can click it. It names the Linux and has the way to the
// library, sharing, resources and macOS. The pointer leaving it
// puts it away and gives the pointer back to Linux. ("edgeBar" in the
// defaults turns it off; the chords work whether it shows or not.)
import AppKit
import SwiftUI

private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A short, continuous push. Discard isolated flicks and old motion.
struct EdgePush {
    private var distance: CGFloat = 0
    private var start: TimeInterval = 0
    private var last: TimeInterval = -.infinity

    mutating func update(atTop: Bool, dx: CGFloat, dy: CGFloat, now: TimeInterval) -> Bool {
        guard atTop, dy < 0, abs(dy) > abs(dx) else {
            self = EdgePush()
            return false
        }
        if now - last > 0.12 { distance = 0; start = now }
        last = now
        distance -= dy
        guard distance > 90, now - start >= 0.12 else { return false }
        self = EdgePush()
        return true
    }
}

struct EdgeHover {
    let pill: NSRect
    let shown: TimeInterval
    private var left: TimeInterval?
    private var entered = false

    init(pill: NSRect, shown: TimeInterval) {
        self.pill = pill
        self.shown = shown
    }

    mutating func dismiss(at point: NSPoint, now: TimeInterval) -> Bool {
        if pill.insetBy(dx: -6, dy: -6).contains(point) {
            entered = true
            left = nil
            return false
        }
        // Allow travel from the top edge to the controls. Once inside,
        // moving away in any direction returns control to Linux.
        if !entered, point.y >= pill.maxY, abs(point.x - pill.midX) <= pill.width / 2 + 12 {
            left = nil
            return now - shown >= 1.2
        }
        let since = left ?? now
        left = since
        return now - since >= 0.12
    }
}

final class EdgeBar {
    private let panel: NSPanel
    private var watch: Timer?

    init(over window: NSWindow, machine: Machine, action: @escaping (GuestAction) -> Void,
         mac: @escaping () -> Void, gone: @escaping () -> Void) {
        let f = (window.screen ?? NSScreen.main)?.frame ?? window.frame
        let host = FirstClickHost(rootView: EdgeBarView(machine: machine, action: action, mac: mac,
                                                        compact: f.width < 950))
        let size = host.fittingSize
        // Under the notch, where the screen has one.
        let top = f.maxY - (window.screen?.safeAreaInsets.top ?? 0) - 10
        panel = NSPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary, .moveToActiveSpace]
        panel.contentView = host
        panel.alphaValue = 0
        panel.orderFront(nil)
        let pill = panel.frame.insetBy(dx: 30, dy: 15).offsetBy(dx: 0, dy: 15)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        var hover = EdgeHover(pill: pill, shown: ProcessInfo.processInfo.systemUptime)
        watch = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
            if hover.dismiss(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime) { gone() }
        }
    }

    func close() {
        watch?.invalidate()
        watch = nil
        panel.orderOut(nil)
    }
}

struct EdgeBarView: View {
    let machine: Machine
    let action: (GuestAction) -> Void
    let mac: () -> Void
    var compact = false

    var body: some View {
        HStack(spacing: 4) {
            DistroMark(distro: machine.distro, size: 26)
            Text(machine.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: 130, alignment: .leading).fixedSize()
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                .padding(.leading, 5).padding(.trailing, 10)
            Divider().frame(height: 22).padding(.horizontal, 4)
            ForEach([GuestAction.library, .sharing, .resources, .exitFullScreen], id: \.self) { item in
                Button { action(item) } label: {
                    if compact, item != .exitFullScreen {
                        Label(item.label, systemImage: item.symbol).labelStyle(.iconOnly)
                    } else {
                        Label(item.label, systemImage: item.symbol)
                    }
                }
                .ubutton(.quiet, .small)
                .help(item.help)
            }
            Button(action: mac) {
                HStack(spacing: 8) {
                    Text("Switch to macOS")
                    Text("⌃⌥⌘H").font(.system(size: 11, weight: .medium, design: .monospaced)).opacity(0.9)
                }
            }.ubutton(.primary).fixedSize()
        }
        .fixedSize()
        .padding(.leading, 12).padding(.trailing, 7).frame(height: 46)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.edge))
        .shadow(color: .black.opacity(0.24), radius: 12, y: 6)
        .padding(.horizontal, 30).padding(.bottom, 30)
    }
}

extension App {
    /// The pointer, the guest's, pushed up against the middle of the top
    /// edge of a screen: enough of that brings the bar. True when it did.
    func pushedAtTop(dx: CGFloat, dy: CGFloat) -> Bool {
        guard edgeBar == nil, UserDefaults.standard.object(forKey: "edgeBar") as? Bool ?? true,
              let w = cursorWindow(), let hot = w.view.overlay.hotSpot() else { return false }
        let picture = w.view.tiles.rect(in: w.view.bounds)
        // The view's y grows upwards; an event's dy grows downwards. The
        // corners are the desktop's own (a hot corner, a menu).
        let middle = abs(hot.x - picture.midX) < min(180, picture.width * 0.15)
        guard edgePush.update(atTop: middle && hot.y >= picture.maxY - 2,
                              dx: dx, dy: dy, now: ProcessInfo.processInfo.systemUptime) else { return false }
        // A display of macOS's above this one takes the pointer itself.
        let at = w.convertPoint(toScreen: w.view.convert(hot, to: nil))
        if mixed, Screens.display(at: Screens.beyondTop(of: w.frame, x: at.x))?.owner == .mac { return false }
        showEdgeBar(over: w)
        return true
    }

    func showEdgeBar(over w: NSWindow) {
        guard edgeBar == nil, !away, vm?.isRunning == true else { return }
        let machine = Machines.current
        NSLog("Underlay: the bar at the top shows")
        let bar = EdgeBar(over: w, machine: machine,
                          action: { [weak self] in self?.performGuestAction($0) },
                          mac: { [weak self] in
                              self?.hideEdgeBar()
                              NSApp.hide(nil)
                          },
                          gone: { [weak self] in
                              self?.hideEdgeBar()
                              if NSApp.isActive, self?.away == false { self?.takePointer() }
                          })
        edgeBar = bar
        // Keep the pointer at the guest hot spot. Let the user move
        // down to a control rather than warping onto a button.
        releasePointer()
    }

    func hideEdgeBar() {
        if edgeBar != nil { NSLog("Underlay: the bar at the top goes") }
        edgeBar?.close()
        edgeBar = nil
        edgePush = EdgePush()
    }
}

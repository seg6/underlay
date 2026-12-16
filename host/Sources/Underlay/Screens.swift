// The Mac's displays as the guest's scanouts. Each display belongs to Linux
// or to macOS, as its owner was last chosen, and one that is Linux's keeps
// its scanout: the same monitor is the same output in the guest whenever it
// comes back, so the layout made for it there holds. Scanout 0 is the
// built-in panel's alone. A scanout whose display is away (lid closed,
// cable out, given to macOS) is reported to the guest as disconnected.
import AppKit
import CoreGraphics
import IOKit.graphics

struct ScreenMode: Equatable {
    var width: Int
    var height: Int
    var hz: Int
    var widthMM: Int
    var heightMM: Int
    var topInset: CGFloat = 0

    func belowNotch(_ inset: CGFloat, screenHeight: CGFloat) -> Self {
        guard inset > 0, inset < screenHeight else { return self }
        var mode = self
        let fraction = (screenHeight - inset) / screenHeight
        mode.height = max(1, Int((CGFloat(height) * fraction).rounded()))
        mode.heightMM = Int((CGFloat(heightMM) * fraction).rounded())
        mode.topInset = inset
        return mode
    }

    /// A scaled macOS desktop can have a backing store much larger than
    /// the actual panel. Keep its aspect ratio, rotation, refresh and EDID.
    func capped(to panel: CGSize) -> Self {
        guard width > 0, height > 0, panel.width > 0, panel.height > 0 else { return self }
        let landscape = width >= height
        let long = max(panel.width, panel.height), short = min(panel.width, panel.height)
        let factor = min((landscape ? long : short) / CGFloat(width),
                         (landscape ? short : long) / CGFloat(height))
        guard factor < 1 else { return self }
        var mode = self
        mode.width = max(1, Int((CGFloat(width) * factor).rounded()))
        mode.height = max(1, Int((CGFloat(height) * factor).rounded()))
        return mode
    }

    /// underlayd's --display: the size goes into the display's EDID, from
    /// which Linux's desktops choose a scale.
    var arg: String {
        "\(width)x\(height)@\(hz)" + (widthMM > 0 && heightMM > 0 ? "/\(widthMM)x\(heightMM)" : "")
    }
}

/// A mode’s backing pixels can exceed the physical panel. A mode
/// matching its logical size gives us an unscaled fallback for monitors
/// whose driver does not identify a native timing.
struct PanelTiming {
    let pixels: CGSize
    let points: CGSize
    let native: Bool

    static func panel(in timings: [Self], desktop: CGSize) -> CGSize? {
        func largest(_ candidates: [Self]) -> CGSize? {
            candidates.map(\.pixels).max { $0.width * $0.height < $1.width * $1.height }
        }
        let valid = timings.filter { $0.pixels.width > 0 && $0.pixels.height > 0 }
        if let native = largest(valid.filter(\.native)) { return native }
        // Some incomplete lists contain only small compatibility modes.
        // Never shrink below the visible desktop based on those.
        return largest(valid.filter {
            $0.points == $0.pixels &&
                max($0.pixels.width, $0.pixels.height) >= max(desktop.width, desktop.height) &&
                min($0.pixels.width, $0.pixels.height) >= min(desktop.width, desktop.height)
        })
    }
}

/// Which system a display shows.
enum Owner: String {
    case linux, mac

    var other: Owner { self == .linux ? .mac : .linux }
}

/// A display that is connected now.
struct ConnectedDisplay: Identifiable {
    /// What the display is known by across launches and cables.
    let id: String
    let name: String
    let screen: NSScreen
    let owner: Owner
    /// Its scanout, while it is Linux's and one is free.
    let slot: Int?
    /// Linux is to stay below this display's notch. Chosen per display,
    /// and only a display with a notch can take it.
    let hideNotch: Bool
}

enum Screens {
    /// As many scanouts as the guest is started with. The guest sees that
    /// many outputs, most of them disconnected.
    static let count = 8
    static let builtIn = 0
    /// What the built-in panel is assumed to be when it is not online at
    /// launch (lid closed): the 14-inch panel. Corrected when it appears.
    static let builtInFallback = ScreenMode(width: 3024, height: 1964, hz: 120, widthMM: 0, heightMM: 0)
    static let externalFallback = ScreenMode(width: 2560, height: 1440, hz: 120, widthMM: 0, heightMM: 0)

    static func id(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// The display's own identity, not its place in the list macOS gives:
    /// that order changes with cables and with which screen has the menu
    /// bar, and a display picked by it is a different one the next time.
    static func key(_ screen: NSScreen) -> String {
        let d = id(screen)
        if CGDisplayIsBuiltin(d) != 0 { return "built-in" }
        if let uuid = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() {
            return CFUUIDCreateString(nil, uuid) as String
        }
        return "display-\(CGDisplayVendorNumber(d))-\(CGDisplayModelNumber(d))-\(CGDisplaySerialNumber(d))"
    }

    static func notchInset(_ screen: NSScreen) -> CGFloat {
        max(0, screen.safeAreaInsets.top)
    }

    static func mode(_ screen: NSScreen, hideNotch: Bool = false) -> ScreenMode {
        let mode = fullMode(screen)
        return hideNotch ? mode.belowNotch(notchInset(screen), screenHeight: screen.frame.height) : mode
    }

    private static func fullMode(_ screen: NSScreen) -> ScreenMode {
        let scale = screen.backingScaleFactor
        let display = id(screen)
        let mm = CGDisplayScreenSize(display)
        let mode = ScreenMode(width: Int(screen.frame.width * scale), height: Int(screen.frame.height * scale),
                              hz: screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60,
                              widthMM: Int(mm.width.rounded()), heightMM: Int(mm.height.rounded()))
        guard CGDisplayIsBuiltin(display) == 0 else { return mode }
        // Some panels expose their native timing only among duplicate
        // low-resolution modes. Do not guess from the monitor's size.
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] else { return mode }
        let timings = modes.map {
            PanelTiming(pixels: CGSize(width: $0.pixelWidth, height: $0.pixelHeight),
                        points: CGSize(width: $0.width, height: $0.height),
                        native: $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0)
        }
        guard let panel = PanelTiming.panel(in: timings, desktop: screen.frame.size) else { return mode }
        return mode.capped(to: panel)
    }

    /// The camera housing at the top of a MacBook's panel, in the scanout's
    /// pixels, origin top left: the gap between the two unobscured top
    /// corners, as deep as the safe area's top inset. Nil for a screen
    /// without one.
    static func notch(_ screen: NSScreen) -> (x: Int, width: Int, height: Int)? {
        let top = notchInset(screen)
        guard top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else {
            return nil
        }
        // The left area starts at the screen's left edge, so its width is
        // where the notch starts, whatever coordinates the areas are in.
        let scale = screen.backingScaleFactor
        let width = screen.frame.width - left.width - right.width
        guard width > 0 else { return nil }
        return (Int((left.width * scale).rounded()), Int((width * scale).rounded()), Int((top * scale).rounded()))
    }

    // What is remembered of every display seen: its owner, the scanout it
    // had, and when it was last connected.
    private static let storeKey = "displays"
    private static let newOwnerKey = "newDisplayOwner"

    private struct Known {
        var owner: Owner
        var slot: Int?
        var seen: Double
        var hideNotch: Bool

        init(_ d: [String: Any], fallback: Owner) {
            owner = (d["owner"] as? String).flatMap(Owner.init) ?? fallback
            slot = d["slot"] as? Int
            seen = d["seen"] as? Double ?? 0
            hideNotch = d["hideNotch"] as? Bool ?? false
        }

        var dictionary: [String: Any] {
            var d: [String: Any] = ["owner": owner.rawValue, "seen": seen]
            if let slot { d["slot"] = slot }
            if hideNotch { d["hideNotch"] = true }
            return d
        }
    }

    /// Whose a display is when it is connected for the first time.
    static var newOwner: Owner {
        get { UserDefaults.standard.string(forKey: newOwnerKey).flatMap(Owner.init) ?? .linux }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: newOwnerKey) }
    }

    private static func load() -> [String: Known] {
        let raw = UserDefaults.standard.dictionary(forKey: storeKey) as? [String: [String: Any]] ?? [:]
        return raw.mapValues { Known($0, fallback: newOwner) }
    }

    private static func save(_ known: [String: Known]) {
        UserDefaults.standard.set(known.mapValues(\.dictionary), forKey: storeKey)
    }

    /// A machine with displays of its own keeps the choice in its record;
    /// otherwise it is the app's, for every machine.
    static func setOwner(_ owner: Owner, of key: String) {
        if var own = Machines.current.displays {
            own[key] = owner.rawValue
            Machines.update { $0.displays = own }
        } else {
            setDefaultOwner(owner, of: key)
        }
    }

    static func setDefaultOwner(_ owner: Owner, of key: String) {
        var known = load()
        var k = known[key] ?? Known([:], fallback: newOwner)
        k.owner = owner
        known[key] = k
        save(known)
    }

    /// Off unless chosen, so an existing setup is not changed. It is the
    /// app's choice for the display, whichever machine runs.
    static func setHideNotch(_ on: Bool, of key: String) {
        var known = load()
        var k = known[key] ?? Known([:], fallback: newOwner)
        k.hideNotch = on
        known[key] = k
        save(known)
    }

    /// Every display chosen to stay below its notch, connected or not.
    static var hiddenNotches: Set<String> {
        Set(load().filter(\.value.hideNotch).keys)
    }

    /// The displays connected now, each with its owner and, for Linux's,
    /// its scanout. A display keeps the scanout it had; one that never had
    /// any takes a scanout no known display remembers, and failing that the
    /// one of the display that has been away longest.
    /// `defaults`: as the app's settings have it, whatever the current
    /// machine's own say; nothing is written then.
    static func connected(defaults: Bool = false, machine: Machine? = nil) -> [ConnectedDisplay] {
        var known = load()
        let own = defaults ? nil : (machine ?? Machines.current).displays
        func owner(_ key: String) -> Owner { own?[key].flatMap(Owner.init) ?? known[key]!.owner }
        let before = known.mapValues(\.dictionary) as NSDictionary
        let now = Date().timeIntervalSince1970
        let screens = NSScreen.screens.map { (key: key($0), screen: $0) }
        for s in screens {
            var k = known[s.key] ?? Known([:], fallback: newOwner)
            // Whole days: this is for telling old from recent, and a finer
            // time would write the defaults at every look.
            k.seen = (now / 86400).rounded(.down) * 86400
            known[s.key] = k
        }
        let linux = screens.map(\.key).filter { owner($0) == .linux }
        let slots = assignSlots(linux, remembered: known.mapValues { ($0.slot, $0.seen) })
        for key in linux where slots[key] == nil { NSLog("Underlay: no scanout left for %@", key) }
        let taken = Set(slots.values)
        for (key, k) in known {
            if let slot = slots[key] { known[key]!.slot = slot }
            else if let slot = k.slot, taken.contains(slot) { known[key]!.slot = nil }
        }
        if !defaults, machine == nil, !(known.mapValues(\.dictionary) as NSDictionary).isEqual(before) { save(known) }
        return screens.map {
            ConnectedDisplay(id: $0.key, name: $0.screen.localizedName, screen: $0.screen,
                             owner: owner($0.key), slot: slots[$0.key],
                             hideNotch: known[$0.key]!.hideNotch && notchInset($0.screen) > 0)
        }
    }

    /// Reserve existing Linux outputs before assigning new ones. A screen
    /// temporarily handed to macOS still has a remembered slot. Reuse that
    /// slot only when no unused or older one is available.
    static func assignSlots(_ linux: [String], remembered: [String: (slot: Int?, seen: Double)]) -> [String: Int] {
        var free = Set(1..<count)
        var slots: [String: Int] = [:]
        if linux.contains("built-in") { slots["built-in"] = builtIn }
        for key in linux where slots[key] == nil {
            if let slot = remembered[key]?.slot, free.remove(slot) != nil { slots[key] = slot }
        }
        var claims: [Int: Double] = [:]
        for k in remembered.values {
            if let slot = k.slot { claims[slot] = max(claims[slot] ?? 0, k.seen) }
        }
        for key in linux where slots[key] == nil {
            guard let slot = free.min(by: { (claims[$0] ?? 0, $0) < (claims[$1] ?? 0, $1) }) else { break }
            free.remove(slot)
            slots[key] = slot
        }
        return slots
    }

    /// Just past the top edge of a window, as the pointer leaves upwards. A
    /// view that stops below the notch's strip is lower than the window, so
    /// this is the window's edge, not the view's.
    static func beyondTop(of window: NSRect, x: CGFloat) -> NSPoint {
        NSPoint(x: x, y: window.maxY + 3)
    }

    /// The display on each scanout now.
    static func current() -> [Int: ConnectedDisplay] {
        var out: [Int: ConnectedDisplay] = [:]
        for d in connected() { if let slot = d.slot { out[slot] = d } }
        return out
    }

    /// Whether a connected display is macOS's: Linux and macOS are then
    /// side by side, and the pointer goes from one to the other.
    static var mixed: Bool { connected().contains { $0.owner == .mac } }

    /// The connected display a point of the Mac's desktop is on (AppKit's
    /// coordinates).
    static func display(at point: NSPoint) -> ConnectedDisplay? {
        // Its top row and right column too, which a rectangle leaves out.
        connected().first { $0.screen.frame.insetBy(dx: -0.5, dy: -0.5).contains(point) }
    }
}

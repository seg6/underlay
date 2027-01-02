// The built-in trackpad's contacts from MultitouchSupport, the private
// framework under AppKit's touches. AppKit gives each touch's position only;
// this gives its size too, which the guest's libinput needs to tell a
// resting palm or thumb from a finger. Loaded at run time: without it, or
// on a Mac where it changed, the app keeps using AppKit's touches.
import Foundation
import IOKit

/// One contact on the trackpad: position as a fraction of the surface
/// (origin bottom left, as NSTouch), the ellipse's axes in millimetres.
struct Contact {
    let id: AnyHashable
    let x: Double
    let y: Double
    let major: Double
    let minor: Double
}

final class Multitouch {
    /// Called on the framework's thread with the contacts down now, every
    /// frame while any are, and once with none after the last lifts.
    private static var onFrame: (([Contact]) -> Void)?

    /// The framework's per-contact record, MTTouch, as read by offset.
    private enum Touch {
        static let stride = 96
        static let pathIndex = 16, state = 20
        static let x = 32, y = 36
        static let majorAxis = 60, minorAxis = 64
    }

    /// MTTouchState: the finger made contact, or is touching.
    private static let touching: ClosedRange<Int32> = 3...4

    /// With UNDERLAY_INPUT_LOG=1, the trackpad's frame rate: every 500
    /// frames, the intervals between them (those under 50 ms).
    private static let logRate = ProcessInfo.processInfo.environment["UNDERLAY_INPUT_LOG"] == "1"
    private static var lastFrame = 0.0
    private static var intervals: [Double] = []

    private static func rate(_ timestamp: Double) {
        guard logRate else { return }
        let d = (timestamp - lastFrame) * 1000
        lastFrame = timestamp
        if d > 0 && d < 50 { intervals.append(d) }
        guard intervals.count >= 500 else { return }
        let sorted = intervals.sorted()
        intervals = []
        NSLog("Underlay: trackpad frames every %.2f ms (5%% %.2f, 95%% %.2f, longest %.2f)",
              sorted[250], sorted[25], sorted[475], sorted[499])
    }

    private typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

    private static let framework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
    private static let lock = NSLock()
    private static let callback: Callback = { _, touches, count, timestamp, _ in
        lock.lock(); defer { lock.unlock() }
        guard let onFrame else { return 0 }
        Multitouch.rate(timestamp)
        var contacts: [Contact] = []
        if let touches {
            for i in 0..<Int(max(count, 0)) {
                let t = touches + i * Touch.stride
                func int(_ o: Int) -> Int32 { t.loadUnaligned(fromByteOffset: o, as: Int32.self) }
                func float(_ o: Int) -> Double { Double(t.loadUnaligned(fromByteOffset: o, as: Float.self)) }
                guard Multitouch.touching.contains(int(Touch.state)) else { continue }
                contacts.append(Contact(id: AnyHashable(int(Touch.pathIndex)), x: float(Touch.x), y: float(Touch.y),
                                        major: float(Touch.majorAxis), minor: float(Touch.minorAxis)))
            }
        }
        onFrame(contacts)
        return 0
    }

    private let disconnect: () -> Void

    deinit { disconnect() }

    /// The Touch Bar is built in too. If the driver doesn't tell us
    /// which is the trackpad, take a lone built-in device, else let
    /// AppKit supply the touches.
    static func reader<Device>(_ devices: [Device], builtIn: (Device) -> Bool,
                               trackpad: (Device) -> Bool) -> Device? {
        let candidates = devices.filter(builtIn)
        if let pad = candidates.first(where: trackpad) { return pad }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// Starts reading the built-in trackpad, or nil when there is none or
    /// the framework is not as expected.
    init?(onFrame: @escaping ([Contact]) -> Void) {
        guard let h = Self.framework,
              let createList = dlsym(h, "MTDeviceCreateList"),
              let isBuiltIn = dlsym(h, "MTDeviceIsBuiltIn"),
              let register = dlsym(h, "MTRegisterContactFrameCallback"),
              let unregister = dlsym(h, "MTUnregisterContactFrameCallback"),
              let start = dlsym(h, "MTDeviceStart"),
              let stop = dlsym(h, "MTDeviceStop")
        else { return nil }
        typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
        typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
        typealias Service = @convention(c) (UnsafeMutableRawPointer) -> io_service_t
        typealias Register = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
        typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
        typealias Stop = @convention(c) (UnsafeMutableRawPointer) -> Void
        guard let list = unsafeBitCast(createList, to: CreateList.self)()?.takeRetainedValue() as? [AnyObject]
        else { return nil }
        let devices = list.map { Unmanaged.passUnretained($0).toOpaque() }
        let service = dlsym(h, "MTDeviceGetService").map { unsafeBitCast($0, to: Service.self) }
        guard let device = Self.reader(devices, builtIn: unsafeBitCast(isBuiltIn, to: IsBuiltIn.self), trackpad: {
            guard let entry = service?($0), entry != 0 else { return false }
            return TrackpadSurface.isTrackpad(entry)
        }) else { return nil }
        // Drain any in-flight frame before releasing the device. Never hold
        // the lock while waiting for the framework to stop its thread.
        disconnect = {
            Self.lock.withLock {
                Self.onFrame = nil
            }
            withExtendedLifetime(list) {
                unsafeBitCast(unregister, to: Register.self)(device, Self.callback)
                unsafeBitCast(stop, to: Stop.self)(device)
            }
        }
        unsafeBitCast(register, to: Register.self)(device, Self.callback)
        guard unsafeBitCast(start, to: Start.self)(device, 0) == 0 else { return nil }
        Self.lock.withLock {
            Self.onFrame = onFrame
        }
    }
}

// The display channel: underlayd sends each scanout's IOSurfaces once, then
// which of them holds the newest frame and what changed. Frames go straight
// to the tiles that changed, on this channel's queue, without a hop through
// the main thread.
import CMach
import Foundation
import IOSurface
import CoreImage
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

/// A compositor can leave its cursor unchanged across window recreation.
/// Preserve the original move time so restoring an idle output does not
/// take pointer ownership away from another display.
struct ScanoutCursor {
    var shape: (image: CGImage, hot: CGPoint)?
    var position: (x: Int32, y: Int32, moved: Date)?

    func restore(on overlay: CursorOverlay) {
        if let position { overlay.move(x: position.x, y: position.y, at: position.moved) }
        overlay.set(image: shape)
    }
}

final class DisplayChannel {
    let name: String
    private let port: mach_port_t
    private let queue = DispatchQueue(label: "underlay.display", qos: .userInteractive)
    private var source: DispatchSourceMachReceive?
    private var scanouts: [UInt32: (generation: UInt32, surfaces: [IOSurface])] = [:]
    private var shown: [UInt32: (surface: IOSurface, flush: UInt64)] = [:]
    private var bootStart: UInt64 = 0
    private var sizes: [UInt32: (width: Int, height: Int)] = [:]
    private var cursors: [UInt32: ScanoutCursor] = [:]
    /// Where each scanout is shown, set from the main thread before frames come.
    private let layersLock = NSLock()
    private var layers: [UInt32: (tiles: Tiles, pacer: Pacer?, overlay: CursorOverlay?)] = [:]
    /// Called on the main thread when the guest sets a scanout's cursor
    /// (pixels, with the hot spot) or hides it (nil).
    var onCursor: ((_ scanout: UInt32, _ cursor: (image: CGImage, hot: CGPoint)?) -> Void)?
    /// Called on the channel's queue for every frame shown.
    var onFrame: ((_ scanout: UInt32, _ generation: UInt32, _ index: UInt32, _ seq: UInt64) -> Void)?
    let trace = FrameTrace()

    init() throws {
        name = "dev.underlay.display.\(getpid())"
        var kr: kern_return_t = 0
        port = underlay_check_in(name, &kr)
        if port == MACH_PORT_NULL {
            throw NSError(domain: "Underlay", code: Int(kr),
                          userInfo: [NSLocalizedDescriptionKey: "bootstrap_check_in(\(name)) failed: \(kr)"])
        }
    }

    // A login prompt can be static. Keep the latest complete frame
    // even if its window is being recreated during a display change.
    var latestPicture: UInt64? {
        queue.sync { shown.compactMap { layer($0.key) == nil ? nil : $0.value.flush }.max() }
    }

    func newBoot() {
        let start = uptimeNs()
        queue.async { [self] in
            bootStart = start
            for id in scanouts.keys {
                layer(id)?.tiles.clear()
                layer(id)?.pacer?.newSurfaces()
            }
            for id in cursors.keys { hideCursor(id) }
            scanouts.removeAll()
            shown.removeAll()
            sizes.removeAll()
            cursors.removeAll()
        }
    }

    func setLayer(_ tiles: Tiles?, pacer: Pacer? = nil, overlay: CursorOverlay? = nil, for scanout: UInt32) {
        layersLock.lock()
        layers[scanout] = tiles.map { ($0, pacer, overlay) }
        layersLock.unlock()
        // Display messages can arrive while a window is being recreated.
        // Only the most recently attached window should receive a replay.
        queue.async { [self] in
            guard let tiles, layer(scanout)?.tiles === tiles else { return }
            if let size = sizes[scanout] {
                tiles.configure(width: size.width, height: size.height)
                overlay?.set(scanoutSize: CGSize(width: size.width, height: size.height))
                if let ring = scanouts[scanout], let frame = shown[scanout]?.surface,
                   let index = ring.surfaces.firstIndex(where: { $0 === frame }) {
                    tiles.show(ring.surfaces, index: index,
                               damage: CGRect(x: 0, y: 0, width: size.width, height: size.height))
                }
            }
            if let overlay, let cursor = cursors[scanout] {
                cursor.restore(on: overlay)
                notifyCursor(scanout, cursor.shape)
            }
        }
    }

    private func notifyCursor(_ scanout: UInt32, _ cursor: (image: CGImage, hot: CGPoint)?) {
        guard let target = layer(scanout)?.tiles else { return }
        DispatchQueue.main.async { [weak self, weak target] in
            guard let self, let target, self.layer(scanout)?.tiles === target else { return }
            self.onCursor?(scanout, cursor)
        }
    }

    private func hideCursor(_ scanout: UInt32) {
        overlay(scanout)?.clear()
        notifyCursor(scanout, nil)
    }

    private func layer(_ scanout: UInt32) -> (tiles: Tiles, pacer: Pacer?)? {
        layersLock.lock()
        defer { layersLock.unlock() }
        return layers[scanout].map { ($0.tiles, $0.pacer) }
    }

    private func overlay(_ scanout: UInt32) -> CursorOverlay? {
        layersLock.lock()
        defer { layersLock.unlock() }
        return layers[scanout]?.overlay
    }

    func start() {
        let s = DispatchSource.makeMachReceiveSource(port: port, queue: queue)
        s.setEventHandler { [weak self] in self?.drain() }
        s.resume()
        source = s
    }

    /// Writes each scanout's newest frame to `<dir>/scanout-<n>.png`, what
    /// its tiles show together to `<dir>/tiles-<n>.png`, and the guest's
    /// cursor over it to `<dir>/cursor-<n>.png`.
    func snapshot(to dir: URL) {
        queue.async { [self] in
            let ctx = CIContext()
            for (scanout, frame) in shown {
                let image = CIImage(ioSurface: frame.surface)
                guard let cg = ctx.createCGImage(image, from: image.extent) else { continue }
                write(cg, to: dir.appendingPathComponent("scanout-\(scanout).png"))
            }
            for scanout in shown.keys {
                if let image = layer(scanout)?.tiles.composite() {
                    write(image, to: dir.appendingPathComponent("tiles-\(scanout).png"))
                }
            }
            for (scanout, cursor) in cursors {
                if let shape = cursor.shape {
                    write(shape.image, to: dir.appendingPathComponent("cursor-\(scanout).png"))
                }
            }
        }
    }

    /// The first screen as it shows now, for the library's picture of it.
    func picture(_ done: @escaping (CGImage?) -> Void) {
        queue.async { [self] in
            var image: CGImage?
            if let scanout = shown.keys.sorted().first {
                image = layer(scanout)?.tiles.composite()
                if image == nil, let surface = shown[scanout]?.surface {
                    let ci = CIImage(ioSurface: surface)
                    image = CIContext().createCGImage(ci, from: ci.extent)
                }
            }
            DispatchQueue.main.async { done(image) }
        }
    }

    private func write(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        NSLog("display channel: wrote %@", url.path)
    }

    private func drain() {
        let size = 24 + 20 + Proto.cursorMax * Proto.cursorMax * 4 + 64
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buf.deallocate() }
        while true {
            let header = buf.assumingMemoryBound(to: mach_msg_header_t.self)
            let kr = mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, mach_msg_size_t(size), port, 0, mach_port_name_t(MACH_PORT_NULL))
            if kr == MACH_RCV_TIMED_OUT { return }
            if kr != MACH_MSG_SUCCESS {
                NSLog("display channel: mach_msg: %d", kr)
                return
            }
            handle(buf, header.pointee, received: uptimeNs())
        }
    }

    private func u32(_ buf: UnsafeMutableRawPointer, _ at: Int) -> UInt32 {
        buf.loadUnaligned(fromByteOffset: at, as: UInt32.self)
    }

    private func handle(_ buf: UnsafeMutableRawPointer, _ h: mach_msg_header_t, received: UInt64) {
        switch h.msgh_id {
        case Proto.surfaces:
            // body at 24, RING port descriptors of 12 bytes from 28.
            let tail = 28 + 12 * Proto.ring
            var surfaces: [IOSurface] = []
            for i in 0..<Proto.ring {
                let p = u32(buf, 28 + 12 * i)
                if let s = IOSurfaceLookupFromMachPort(p) {
                    surfaces.append(unsafeBitCast(s, to: IOSurface.self))
                }
                mach_port_deallocate(mach_task_self_, p)
            }
            let scanout = u32(buf, tail), generation = u32(buf, tail + 4)
            overlay(scanout)?.set(scanoutSize: CGSize(width: Int(u32(buf, tail + 8)), height: Int(u32(buf, tail + 12))))
            NSLog("display channel: scanout %u is %ux%u (generation %u)", scanout, u32(buf, tail + 8), u32(buf, tail + 12), generation)
            shown[scanout] = nil
            guard surfaces.count == Proto.ring else {
                scanouts[scanout] = nil
                sizes[scanout] = nil
                layer(scanout)?.tiles.clear()
                NSLog("display channel: scanout %u: could not look up its surfaces", scanout)
                return
            }
            scanouts[scanout] = (generation, surfaces)
            let size = (width: Int(u32(buf, tail + 8)), height: Int(u32(buf, tail + 12)))
            sizes[scanout] = size
            if let target = layer(scanout) {
                target.pacer?.newSurfaces()
                target.tiles.configure(width: size.width, height: size.height)
                // A new scanout mode can change the Mac cursor scale
                // without the guest sending a new shape.
                if let shape = cursors[scanout]?.shape { notifyCursor(scanout, shape) }
            }
        case Proto.frame:
            let scanout = u32(buf, 24), generation = u32(buf, 28), index = u32(buf, 32)
            let dropped = u32(buf, 36)
            let seq = buf.loadUnaligned(fromByteOffset: 40, as: UInt64.self)
            let flush = buf.loadUnaligned(fromByteOffset: 48, as: UInt64.self)
            let damage = CGRect(x: Int(u32(buf, 56)), y: Int(u32(buf, 60)), width: Int(u32(buf, 64)), height: Int(u32(buf, 68)))
            guard let s = scanouts[scanout], s.generation == generation, Int(index) < s.surfaces.count else { return }
            // The Mach port survives reboot, as do queued messages. Ring
            // generation and sequence numbers both restart in the new VM.
            guard flush >= bootStart, flush > (shown[scanout]?.flush ?? 0) else { return }
            shown[scanout] = (s.surfaces[Int(index)], flush)
            guard let (tiles, pacer) = layer(scanout) else { return }
            guard tiles.show(s.surfaces, index: Int(index), damage: damage) else { return }
            let applied = uptimeNs()
            let times = Stutter.Times(
                released: buf.loadUnaligned(fromByteOffset: 72, as: UInt64.self), why: u32(buf, 80),
                flush: flush, received: received, applied: applied)
            pacer?.applied(generation: generation, index: index, seq: seq, times: times, dropped: dropped)
            if trace.isOn {
                trace.frame(scanout: scanout, seq: seq, dropped: dropped, flushNs: flush, recvNs: received, appliedNs: applied)
            }
            onFrame?(scanout, generation, index, seq)
        case Proto.disabled:
            let scanout = u32(buf, 24)
            scanouts[scanout] = nil
            sizes[scanout] = nil
            shown[scanout] = nil
            cursors[scanout] = nil
            hideCursor(scanout)
            layer(scanout)?.pacer?.newSurfaces()
            layer(scanout)?.tiles.clear()
        case Proto.cursor:
            let scanout = u32(buf, 24), width = Int(u32(buf, 28)), height = Int(u32(buf, 32))
            let hot = CGPoint(x: Int(u32(buf, 36)), y: Int(u32(buf, 40)))
            var cursor: (image: CGImage, hot: CGPoint)?
            if width > 0, height > 0, width <= Proto.cursorMax, height <= Proto.cursorMax,
               let data = CFDataCreate(nil, buf.advanced(by: 44).assumingMemoryBound(to: UInt8.self), width * height * 4),
               let provider = CGDataProvider(data: data),
               let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                       | CGBitmapInfo.byteOrder32Little.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) {
                cursor = (image, hot)
            }
            cursors[scanout, default: ScanoutCursor()].shape = cursor
            overlay(scanout)?.set(image: cursor)
            notifyCursor(scanout, cursor)
        case Proto.cursorMove:
            let scanout = u32(buf, 24)
            let x = buf.loadUnaligned(fromByteOffset: 28, as: Int32.self), y = buf.loadUnaligned(fromByteOffset: 32, as: Int32.self)
            let moved = Date()
            cursors[scanout, default: ScanoutCursor()].position = (x, y, moved)
            overlay(scanout)?.move(x: x, y: y, at: moved)
            if trace.isOn { trace.cursor(scanout: scanout, recvNs: received, appliedNs: uptimeNs()) }
        default:
            NSLog("display channel: unknown message %d", h.msgh_id)
            mach_msg_destroy(UnsafeMutablePointer(mutating: buf.assumingMemoryBound(to: mach_msg_header_t.self)))
        }
    }
}

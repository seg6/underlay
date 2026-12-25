import Darwin
import Foundation

enum Frames {
    static let maximum = 16384

    static func read(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }

    static func write(_ fd: Int32, from buffer: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }

    static func receive(_ fd: Int32) -> Data? {
        var length: UInt32 = 0
        guard withUnsafeMutableBytes(of: &length, { read(fd, into: $0) }) else { return nil }
        let count = Int(UInt32(bigEndian: length))
        guard (14...maximum).contains(count) else {
            fputs("underlay-netd: invalid Ethernet frame length \(count)\n", stderr)
            return nil
        }
        var frame = Data(count: count)
        return frame.withUnsafeMutableBytes { read(fd, into: $0) } ? frame : nil
    }

    static func send(_ fd: Int32, _ frame: UnsafeRawBufferPointer) -> Bool {
        guard (14...maximum).contains(frame.count) else { return false }
        var length = UInt32(frame.count).bigEndian
        return withUnsafeBytes(of: &length) { write(fd, from: $0) } && write(fd, from: frame)
    }

    static func relay(_ fd: Int32, maximum: Int, transmit: (Data) -> Bool) {
        while let frame = receive(fd) {
            guard frame.count <= maximum else {
                fputs("underlay-netd: guest frame exceeds vmnet packet size\n", stderr)
                return
            }
            guard transmit(frame) else { return }
        }
    }
}

/// Keeps the descriptor open while a packet callback is using it.
final class Connection {
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    func set(_ fd: Int32) {
        lock.lock()
        descriptor = fd
        lock.unlock()
    }

    func deliver(_ frame: UnsafeRawBufferPointer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return true }
        guard Frames.send(descriptor, frame) else {
            fputs("underlay-netd: failed to deliver a frame to the guest\n", stderr)
            shutdown(descriptor, SHUT_RDWR)
            return false
        }
        return true
    }

    func shutdownClient() {
        lock.lock()
        if descriptor >= 0 { shutdown(descriptor, SHUT_RDWR) }
        lock.unlock()
    }

    func closeClient() {
        lock.lock()
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
        lock.unlock()
    }
}

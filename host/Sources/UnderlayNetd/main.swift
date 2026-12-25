import Darwin
import Foundation
import vmnet

func failure(_ message: String) -> Never {
    fputs("underlay-netd: \(message)\n", stderr)
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 5, arguments[1] == "--socket", arguments[3] == "--interface" else {
    failure("usage: underlay-netd --socket PATH --interface INTERFACE")
}
let socketPath = arguments[2]
let hostInterface = arguments[4]
guard !hostInterface.isEmpty else { failure("missing interface") }
signal(SIGPIPE, SIG_IGN)

let queue = DispatchQueue(label: "underlay-netd.vmnet")
let connection = Connection()
let stateLock = NSLock()
var stopping = false
var failed = false
var listener: Int32 = -1
func closeListener() {
    stateLock.lock()
    if listener >= 0 { close(listener) }
    listener = -1
    stateLock.unlock()
}
var signals = [DispatchSourceSignal]()
for number in [SIGINT, SIGTERM] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
        stateLock.lock()
        stopping = true
        if listener >= 0 { shutdown(listener, SHUT_RDWR) }
        stateLock.unlock()
        connection.shutdownClient()
    }
    source.resume()
    signals.append(source)
}
let started = DispatchSemaphore(value: 0)
var startStatus = vmnet_return_t.VMNET_FAILURE
var maximumPacket = 0
let description = xpc_dictionary_create(nil, nil, 0)
xpc_dictionary_set_uint64(description, vmnet_operation_mode_key, UInt64(operating_modes_t.VMNET_BRIDGED_MODE.rawValue))
xpc_dictionary_set_string(description, vmnet_shared_interface_name_key, hostInterface)
guard let interface = vmnet_start_interface(description, queue, { status, parameters in
    startStatus = status
    if let parameters { maximumPacket = Int(xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key)) }
    started.signal()
}) else { failure("vmnet could not start the interface") }
guard started.wait(timeout: .now() + 30) == .success else { failure("vmnet interface startup timed out") }
guard startStatus == .VMNET_SUCCESS else { failure("vmnet interface startup failed: \(startStatus.rawValue)") }

@discardableResult func stopInterface() -> Bool {
    let done = DispatchSemaphore(value: 0)
    var stopped = false
    let result = vmnet_stop_interface(interface, queue) { status in
        stopped = status == .VMNET_SUCCESS
        if status != .VMNET_SUCCESS { fputs("underlay-netd: vmnet stop failed: \(status.rawValue)\n", stderr) }
        done.signal()
    }
    if result != .VMNET_SUCCESS {
        fputs("underlay-netd: vmnet stop could not be scheduled: \(result.rawValue)\n", stderr)
    } else if done.wait(timeout: .now() + 10) != .success {
        fputs("underlay-netd: vmnet stop timed out\n", stderr)
    }
    return result == .VMNET_SUCCESS && stopped
}

stateLock.lock()
let cancelled = stopping
stateLock.unlock()
if cancelled {
    exit(stopInterface() ? 0 : 1)
}

guard (14...Frames.maximum).contains(maximumPacket) else {
    stopInterface()
    failure("unsupported vmnet maximum packet size \(maximumPacket)")
}
let callbackStatus = vmnet_interface_set_event_callback(interface, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) { _, _ in
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: maximumPacket, alignment: 16)
    defer { buffer.deallocate() }
    while true {
        var vector = iovec(iov_base: buffer, iov_len: maximumPacket)
        var count: Int32 = 1
        let result = withUnsafeMutablePointer(to: &vector) { ptr in
            var packet = vmpktdesc(vm_pkt_size: maximumPacket, vm_pkt_iov: ptr, vm_pkt_iovcnt: 1, vm_flags: 0)
            let result = vmnet_read(interface, &packet, &count)
            if result == .VMNET_SUCCESS && count == 1 {
                let size = packet.vm_pkt_size
                if (14...maximumPacket).contains(size) {
                    _ = connection.deliver(UnsafeRawBufferPointer(start: buffer, count: size))
                } else {
                    fputs("underlay-netd: vmnet returned an invalid packet size \(size)\n", stderr)
                }
            }
            return result
        }
        guard result == .VMNET_SUCCESS, count == 1 else {
            if result != .VMNET_SUCCESS {
                fputs("underlay-netd: vmnet read failed: \(result.rawValue)\n", stderr)
                stateLock.lock()
                stopping = true
                failed = true
                if listener >= 0 { shutdown(listener, SHUT_RDWR) }
                stateLock.unlock()
                connection.shutdownClient()
            }
            return
        }
    }
}
guard callbackStatus == .VMNET_SUCCESS else {
    stopInterface()
    failure("vmnet callback registration failed: \(callbackStatus.rawValue)")
}

stateLock.lock()
listener = socket(AF_UNIX, SOCK_STREAM, 0)
stateLock.unlock()
guard listener >= 0 else {
    stopInterface()
    failure("socket: \(String(cString: strerror(errno)))")
}
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let socketBytes = Array(socketPath.utf8CString)
guard socketBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
    closeListener()
    stopInterface()
    failure("socket path is too long")
}
withUnsafeMutableBytes(of: &address.sun_path) { destination in
    socketBytes.withUnsafeBytes { destination.copyMemory(from: $0) }
}
let bound = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard bound == 0 else {
    let error = String(cString: strerror(errno))
    closeListener()
    stopInterface()
    failure("bind: \(error)")
}
guard chmod(socketPath, 0o600) == 0, listen(listener, 1) == 0 else {
    let error = String(cString: strerror(errno))
    closeListener()
    unlink(socketPath)
    stopInterface()
    failure("listen: \(error)")
}

var lastClient = Date()
while true {
    stateLock.lock()
    let finished = stopping
    stateLock.unlock()
    if finished || Date().timeIntervalSince(lastClient) > 60 { break }
    var pollFD = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    let ready = poll(&pollFD, 1, 1000)
    if ready < 0 {
        if errno == EINTR { continue }
        fputs("underlay-netd: poll: \(String(cString: strerror(errno)))\n", stderr)
        stateLock.lock()
        failed = true
        stateLock.unlock()
        break
    }
    if ready == 0 { continue }
    let fd = accept(listener, nil, nil)
    if fd < 0 {
        if errno == EINTR { continue }
        stateLock.lock()
        if !stopping {
            fputs("underlay-netd: accept: \(String(cString: strerror(errno)))\n", stderr)
            failed = true
        }
        stateLock.unlock()
        break
    }
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
        fputs("underlay-netd: socket timeout: \(String(cString: strerror(errno)))\n", stderr)
        close(fd)
        stateLock.lock()
        failed = true
        stateLock.unlock()
        break
    }
    stateLock.lock()
    if stopping {
        stateLock.unlock()
        close(fd)
        break
    }
    connection.set(fd)
    stateLock.unlock()
    Frames.relay(fd, maximum: maximumPacket) { frame in
        let status: (vmnet_return_t, Int32) = queue.sync {
            frame.withUnsafeBytes { bytes in
                var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &vector) { ptr in
                    var packet = vmpktdesc(vm_pkt_size: bytes.count, vm_pkt_iov: ptr, vm_pkt_iovcnt: 1, vm_flags: 0)
                    var count: Int32 = 1
                    let result = vmnet_write(interface, &packet, &count)
                    return (result, count)
                }
            }
        }
        if status.0 != .VMNET_SUCCESS || status.1 != 1 {
            fputs("underlay-netd: vmnet write failed: \(status.0.rawValue), packets \(status.1)\n", stderr)
            stateLock.lock()
            failed = true
            stopping = true
            stateLock.unlock()
            return false
        }
        return true
    }
    connection.closeClient()
    lastClient = Date()
}
closeListener()
unlink(socketPath)
let stopped = stopInterface()
stateLock.lock()
let error = failed || !stopped
stateLock.unlock()
if error { exit(1) }

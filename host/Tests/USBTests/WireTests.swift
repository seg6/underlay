import Foundation
import Testing
@testable import underlay_usb

private func decode(_ header: [UInt8]) -> Wire.Request? {
    let pipe = Pipe()
    pipe.fileHandleForWriting.write(Data(header))
    pipe.fileHandleForWriting.closeFile()
    return Wire.read(from: pipe.fileHandleForReading.fileDescriptor)
}

@Test func controlRequiresMatchingLengthAndDirection() {
    var header = [UInt8](repeating: 0, count: Wire.headerLength)
    header[3] = 1
    header[15] = 1
    header[27] = 8
    header[40] = 0x80
    header[46] = 8
    #expect(decode(header) != nil)
    header[46] = 9
    #expect(decode(header) == nil)
    header[46] = 8
    header[40] = 0
    #expect(decode(header) == nil)
}

@Test func invalidUSBTransfersAreRejected() {
    var header = [UInt8](repeating: 0, count: Wire.headerLength)
    header[3] = 1
    header[15] = 1
    header[19] = 16
    #expect(decode(header) == nil)
    header[19] = 1
    header[24] = 1
    #expect(decode(header) == nil)
    header[24] = 0
    header[27] = 8
    header[15] = 0
    #expect(decode(header) == nil)
}

@Test func bothUSBStacksReportEndpointStallsAsLinuxEPIPE() {
    #expect(Server.status(Int32(bitPattern: 0xe000_404f)) == -32)
    #expect(Server.status(Int32(bitPattern: 0xe000_5000)) == -32)
    #expect(Server.status(Int32(bitPattern: 0xe000_5001)) == -71)
}

@Test func xhciSpeedIdsMatchLinuxDeviceSpeeds() {
    #expect((0...7).map { Found.linuxSpeed(for: $0) } == [nil, 2, 1, 3, 5, 6, 6, nil])
}

@Test func usbReplacementAndDuplicateModelsHaveDistinctIdentities() {
    var device = Found(service: 0, vendor: 0x1234, product: 0xabcd, name: "Reader",
                       location: 0x12345678, registryID: 0x100001234, linuxSpeed: 3)
    let id = device.identifier
    #expect(id == "1234:abcd@12345678-0000000100001234")
    device.registryID += 1
    #expect(id != device.identifier)
    device.registryID -= 1
    device.location += 1
    #expect(id != device.identifier)
}

@Test func usbConcurrentDisconnectAndUnplugReleaseOnlyOnce() throws {
    var sockets = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { sockets.forEach { _ = close($0) } }
    let queue = DispatchQueue(label: "test.device")
    var releases = 0
    let session = USBSession(socket: sockets[0], queue: queue) { releases += 1 }
    DispatchQueue.concurrentPerform(iterations: 8) { _ in session.stop() }
    queue.sync { #expect(releases == 1) }
    var byte: UInt8 = 0
    #expect(recv(sockets[1], &byte, 1, MSG_DONTWAIT) == 0)
}

@Test func usbRequiresExactVMProcessAndOwner() throws {
    let path = "/tmp/underlay-\(UUID().uuidString)"
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    let client = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(client); close(listener) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    try withUnsafePointer(to: &address) { pointer in
        try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint in
            try #require(bind(listener, endpoint, size) == 0)
            defer { unlink(path) }
            try #require(listen(listener, 1) == 0)
            try #require(connect(client, endpoint, size) == 0)
            #expect(USBSession.matches(client, owner: getuid(), pid: getpid()))
            #expect(!USBSession.matches(client, owner: getuid(), pid: getppid()))
            #expect(!USBSession.matches(client, owner: getuid() + 1, pid: getpid()))
        }
    }
}

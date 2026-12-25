import Darwin
import Foundation
import Testing
@testable import underlay_netd

@Test func streamFramesSurviveFragmentation() throws {
    var sockets = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { close(sockets[0]); close(sockets[1]) }
    let packet = Data(repeating: 0x5a, count: 256)
    var length = UInt32(packet.count).bigEndian
    let encoded = withUnsafeBytes(of: &length) { Data($0) } + packet
    for byte in encoded {
        var byte = byte
        #expect(Darwin.write(sockets[0], &byte, 1) == 1)
    }
    #expect(Frames.receive(sockets[1]) == packet)
    #expect(packet.withUnsafeBytes { Frames.send(sockets[1], $0) })
    #expect(Frames.receive(sockets[0]) == packet)
}

@Test func invalidOrTruncatedFramesAreRejected() throws {
    for size: UInt32 in [0, 13, 16385, UInt32.max] {
        var sockets = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        var length = size.bigEndian
        #expect(Darwin.write(sockets[0], &length, 4) == 4)
        #expect(Frames.receive(sockets[1]) == nil)
        close(sockets[0])
        close(sockets[1])
    }
    var sockets = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { close(sockets[0]); close(sockets[1]) }
    var length = UInt32(14).bigEndian
    #expect(Darwin.write(sockets[0], &length, 4) == 4)
    shutdown(sockets[0], SHUT_WR)
    #expect(Frames.receive(sockets[1]) == nil)
}

@Test func connectionCanBeReplacedAfterDisconnect() throws {
    let connection = Connection()
    let packet = Data(repeating: 7, count: 60)
    for _ in 0..<2 {
        var sockets = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        connection.set(sockets[0])
        #expect(packet.withUnsafeBytes { connection.deliver($0) })
        #expect(Frames.receive(sockets[1]) == packet)
        connection.shutdownClient()
        connection.closeClient()
        close(sockets[1])
    }
}

@Test func relayPassesCompleteFramesAndHonorsPacketLimit() throws {
    var sockets = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { close(sockets[0]); close(sockets[1]) }
    let first = Data(repeating: 1, count: 60)
    let oversized = Data(repeating: 2, count: 128)
    #expect(first.withUnsafeBytes { Frames.send(sockets[0], $0) })
    #expect(oversized.withUnsafeBytes { Frames.send(sockets[0], $0) })
    shutdown(sockets[0], SHUT_WR)
    var received = [Data]()
    Frames.relay(sockets[1], maximum: 100) {
        received.append($0)
        return true
    }
    #expect(received == [first])
}

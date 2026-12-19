// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
// The guest's kernel on one side and the device on the other: requests are
// read from the socket, done on the device, and answered in the order the
// device finishes them.
import Foundation
import IOKit
import IOKit.usb

final class Server {
    private let socket: Int32
    private let device: Device
    private let queue: DispatchQueue

    /// A transfer the device has not finished.
    private struct Pending {
        /// The endpoint's address; 0 for a control transfer.
        var address: UInt8
        /// Asks the device again, after an abort meant for another one.
        var again: () -> Void
        var length: Int
        var attempts = 1
    }
    private var pending: [UInt32: Pending] = [:]
    /// Transfers the guest took back, and the sequence number it asked with.
    private var takenBack: [UInt32: UInt32] = [:]

    init(socket: Int32, device: Device, queue: DispatchQueue) {
        self.socket = socket
        self.device = device
        self.queue = queue
    }

    /// Reads requests until the guest lets go. Not on the device's queue,
    /// which the requests are done on.
    func run() {
        while let request = Wire.read(from: socket) {
            queue.sync { self.handle(request) }
        }
    }

    private func send(_ data: Data) {
        if !Wire.writeAll(socket, data) { shutdown(socket, SHUT_RDWR) }
    }

    private func handle(_ request: Wire.Request) {
        switch request {
        case .unlink(let sequence, let target):
            guard let waiting = pending[target] else {
                // Finished already, and answered: nothing was taken back.
                send(Wire.unlinked(sequence, status: 0))
                return
            }
            takenBack[target] = sequence
            // IOUSBHost aborts everything on an endpoint, not one transfer:
            // the others are asked again as they come back (finished).
            if waiting.address == 0 { device.abortControl() } else { device.abort(address: waiting.address) }
        case .submit(let submit):
            if submit.packets > 0 {
                // Isochronous: cameras and sound. Not done.
                send(Wire.submitted(submit.sequence, status: -Wire.Errno.notImplemented.rawValue))
                return
            }
            let sequence = submit.sequence
            // Bound queued buffers even if a guest floods a stalled endpoint.
            guard pending[sequence] == nil, pending.count < 256,
                  pending.values.reduce(submit.length, { $0 + $1.length }) <= 32 << 20 else {
                shutdown(socket, SHUT_RDWR)
                return
            }
            if submit.endpoint == 0 {
                let ask = { [unowned self] in
                    self.device.control(setup: submit.setup, payload: submit.payload) { status, received in
                        self.finished(sequence, status: status, received: received, sent: submit.isIn ? 0 : submit.payload.count)
                    }
                }
                pending[sequence] = Pending(address: 0, again: ask, length: submit.length)
                ask()
            } else {
                let address = submit.endpoint | (submit.isIn ? 0x80 : 0)
                let ask = { [unowned self] in
                    self.device.transfer(address: address, length: submit.length, payload: submit.payload) { status, received, count in
                        self.finished(sequence, status: status, received: received, sent: submit.isIn ? 0 : count)
                    }
                }
                pending[sequence] = Pending(address: address, again: ask, length: submit.length)
                ask()
            }
        }
    }

    private func finished(_ sequence: UInt32, status: IOReturn, received: Data, sent: Int) {
        // Completions come on the device's queue, but a failure to enqueue
        // is reported from wherever the request was made: the same queue.
        guard var waiting = pending[sequence] else { return }
        if let asked = takenBack.removeValue(forKey: sequence) {
            pending[sequence] = nil
            send(Wire.unlinked(asked, status: -Wire.Errno.reset.rawValue))
            return
        }
        if status == kIOReturnAborted, waiting.attempts < 4 {
            waiting.attempts += 1
            pending[sequence] = waiting
            waiting.again()
            return
        }
        pending[sequence] = nil
        send(Wire.submitted(sequence, status: Server.status(status), received: received, sent: sent))
    }

    /// IOKit's result as the status Linux's drivers expect of a transfer.
    static func status(_ result: IOReturn) -> Int32 {
        switch result {
        case kIOReturnSuccess, kIOReturnUnderrun: return 0
        case kIOUSBPipeStalled, kUSBHostReturnPipeStalled: return -Wire.Errno.stalled.rawValue
        case kIOReturnAborted: return -Wire.Errno.noEntry.rawValue
        case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnOffline: return -Wire.Errno.noDevice.rawValue
        case kIOReturnTimeout, kIOUSBTransactionTimeout: return -Wire.Errno.timedOut.rawValue
        case kIOReturnOverrun: return -Wire.Errno.overflow.rawValue
        case kIOReturnBadArgument, kIOReturnUnsupported: return -Wire.Errno.invalid.rawValue
        default: return -Wire.Errno.protocolError.rawValue
        }
    }
}

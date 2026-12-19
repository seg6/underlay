// Adapted from ratchethq/underlay 475bbc57 (Michael Kuehl), GPL-3.0-only.
// One of the Mac's USB devices, and the guest's transfers done on it with
// IOUSBHost.
//
// macOS has a driver on nearly every device's interfaces, and gives an
// interface to one opener. Taking the whole device from them is "device
// capture", which IOUSBHost allows root. Require exclusive capture so the
// guest cannot issue control requests while macOS still owns interfaces.
import Foundation
import IOKit
import IOKit.usb
import IOUSBHost

// IOKit's results and messages that Swift does not see, being macros.
let kIOUSBPipeStalled = IOReturn(bitPattern: 0xe000_404f)
let kUSBHostReturnPipeStalled = IOReturn(bitPattern: 0xe000_5000)
let kIOUSBTransactionTimeout = IOReturn(bitPattern: 0xe000_4051)
let kIOMessageServiceIsTerminated: UInt32 = 0xe000_0010

struct Found {
    var service: io_service_t
    var vendor: Int
    var product: Int
    var name: String
    var location: UInt32
    var registryID: UInt64
    let linuxSpeed: UInt32

    // A replacement on the same port has a different registry entry.
    var identifier: String {
        String(format: "%04x:%04x@%08x-%016llx", vendor, product, location, registryID)
    }

    /// USBSpeed follows tIOUSBHostConnectionSpeed, the xHCI speed IDs.
    /// Linux swaps full and low and reserves 4 for wireless.
    static func linuxSpeed(for speed: Int) -> UInt32? {
        switch speed {
        case 1: return 2
        case 2: return 1
        case 3: return 3
        case 4: return 5
        case 5, 6: return 6
        default: return nil
        }
    }

    static func all() -> [Found] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [Found] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            func number(_ key: String) -> Int {
                (IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
            }
            let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, nil, 0)?.takeRetainedValue() as? String
            // Hubs stay the Mac's: the devices behind one are given singly.
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS, registryID != 0,
                  number("bDeviceClass") != 9, number("Built-In") == 0, number("locationID") != 0,
                  let speed = linuxSpeed(for: number("USBSpeed")) else {
                IOObjectRelease(service)
                continue
            }
            found.append(Found(service: service, vendor: number("idVendor"), product: number("idProduct"),
                               name: name?.components(separatedBy: .controlCharacters).joined() ?? "USB device", location: UInt32(truncatingIfNeeded: number("locationID")),
                               registryID: registryID, linuxSpeed: speed))
        }
        return found.sorted { $0.location < $1.location }
    }
}

final class Device {
    private let found: Found
    private let device: IOUSBHostDevice
    /// Everything of the device happens on this queue: the guest's requests
    /// in their order, and IOUSBHost's completions.
    let queue: DispatchQueue
    private var interfaces: [IOUSBHostInterface] = []
    private var pipes: [UInt8: IOUSBHostPipe] = [:]

    init(_ found: Found, queue: DispatchQueue, gone: @escaping () -> Void) throws {
        self.found = found
        self.queue = queue
        let interest: IOUSBHostInterestHandler = { _, type, _ in
            if type == kIOMessageServiceIsTerminated { gone() }
        }
        device = try IOUSBHostDevice(__ioService: found.service, options: [.deviceCapture], queue: queue, interestHandler: interest)
    }

    /// Gives the device back to macOS.
    func close() {
        dropInterfaces()
        device.destroy()
    }

    private func dropInterfaces() {
        pipes.removeAll()
        interfaces.forEach { $0.destroy() }
        interfaces.removeAll()
    }

    // MARK: Endpoint zero

    /// A control transfer. Three standard requests change what the Mac
    /// itself keeps of the device, and go through IOUSBHost's own calls for
    /// them; every other is passed on as it is.
    func control(setup: [UInt8], payload: Data, done: @escaping (IOReturn, Data) -> Void) {
        let type = setup[0], request = setup[1]
        let value = UInt16(setup[2]) | UInt16(setup[3]) << 8
        let index = UInt16(setup[4]) | UInt16(setup[5]) << 8
        let length = UInt16(setup[6]) | UInt16(setup[7]) << 8
        switch (type, request) {
        case (0x00, 9):
            done(configure(Int(value)), Data())
            return
        case (0x01, 11):
            done(selectAlternate(interface: Int(index), setting: Int(value)), Data())
            return
        case (0x02, 1) where value == 0:
            done(clearHalt(UInt8(index & 0xff)), Data())
            return
        default:
            break
        }
        let isIn = type & 0x80 != 0
        let data: NSMutableData? = length == 0 ? nil : (isIn ? NSMutableData(length: Int(length)) : NSMutableData(data: payload))
        // The request is the setup packet, byte for byte.
        var asked = IOUSBDeviceRequest()
        withUnsafeMutableBytes(of: &asked) { $0.copyBytes(from: setup) }
        do {
            try device.__enqueue(asked, data: data, completionTimeout: IOUSBHostDefaultControlCompletionTimeout) { status, count in
                if isIn, let data {
                    done(status, Data(bytes: data.bytes, count: min(count, data.length)))
                } else {
                    done(status, Data())
                }
            }
        } catch {
            done((error as NSError).code == 0 ? kIOReturnError : IOReturn(truncatingIfNeeded: (error as NSError).code), Data())
        }
    }

    func abortControl() {
        try? device.__abortDeviceRequests(with: .asynchronous)
    }

    private func configure(_ value: Int) -> IOReturn {
        dropInterfaces()
        do {
            try device.__configure(withValue: value, matchInterfaces: false)
        } catch {
            return IOReturn(truncatingIfNeeded: (error as NSError).code)
        }
        openInterfaces(expected: value == 0 ? 0 : interfaceCount())
        return kIOReturnSuccess
    }

    private func interfaceCount() -> Int {
        guard let descriptor = device.configurationDescriptor else { return 0 }
        return Int(descriptor.pointee.bNumInterfaces)
    }

    /// Opens what interfaces the configuration has made. They appear in the
    /// registry a moment after the device is configured.
    private func openInterfaces(expected: Int) {
        guard expected > 0 else { return }
        var seen = 0
        for _ in 0..<20 {
            var opened: [IOUSBHostInterface] = []
            seen = 0
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(found.service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return }
            while case let child = IOIteratorNext(iterator), child != 0 {
                if IOObjectConformsTo(child, "IOUSBHostInterface") != 0 {
                    seen += 1
                    if let interface = try? IOUSBHostInterface(__ioService: child, options: [], queue: queue, interestHandler: nil) {
                        opened.append(interface)
                    }
                }
                IOObjectRelease(child)
            }
            IOObjectRelease(iterator)
            if seen >= expected {
                interfaces = opened
                return
            }
            opened.forEach { $0.destroy() }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func selectAlternate(interface number: Int, setting: Int) -> IOReturn {
        guard let interface = interfaces.first(where: { Int($0.interfaceDescriptor.pointee.bInterfaceNumber) == number }) else {
            // An interface that is not ours has the setting it has; the
            // first is the one a driver asks for before anything else.
            return setting == 0 ? kIOReturnSuccess : kIOUSBPipeStalled
        }
        pipes.removeAll()
        do {
            try interface.selectAlternateSetting(setting)
            return kIOReturnSuccess
        } catch {
            return IOReturn(truncatingIfNeeded: (error as NSError).code)
        }
    }

    private func clearHalt(_ address: UInt8) -> IOReturn {
        guard let pipe = pipe(address) else { return kIOUSBPipeStalled }
        do {
            try pipe.clearStall()
            return kIOReturnSuccess
        } catch {
            return IOReturn(truncatingIfNeeded: (error as NSError).code)
        }
    }

    // MARK: The other endpoints

    private func pipe(_ address: UInt8) -> IOUSBHostPipe? {
        if let pipe = pipes[address] { return pipe }
        for interface in interfaces {
            if let pipe = try? interface.copyPipe(withAddress: Int(address)) {
                pipes[address] = pipe
                return pipe
            }
        }
        return nil
    }

    /// A bulk or interrupt transfer on the endpoint at `address`.
    func transfer(address: UInt8, length: Int, payload: Data, done: @escaping (IOReturn, Data, Int) -> Void) {
        guard let pipe = pipe(address) else {
            done(kIOUSBPipeStalled, Data(), 0)
            return
        }
        let isIn = address & 0x80 != 0
        let data: NSMutableData? = isIn ? NSMutableData(length: length) : (payload.isEmpty ? nil : NSMutableData(data: payload))
        do {
            try pipe.enqueueIORequest(with: data, completionTimeout: 0) { status, count in
                if isIn, let data {
                    done(status, Data(bytes: data.bytes, count: min(count, data.length)), count)
                } else {
                    done(status, Data(), count)
                }
            }
        } catch {
            done(IOReturn(truncatingIfNeeded: (error as NSError).code), Data(), 0)
        }
    }

    func abort(address: UInt8) {
        try? pipes[address]?.__abort(with: .asynchronous)
    }
}

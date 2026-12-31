import Foundation
import IOKit
import IOUSBHost

/// A Raspberry Pi on a USB port of this Mac, in one of its three states.
nonisolated struct PiDevice: Hashable, Sendable {
    enum State: Hashable, Sendable {
        /// Its ROM waits for a program.
        case waiting
        /// That program runs, and asks for files.
        case asking
        /// Its small Linux offers the drives.
        case offering
        /// Another kind of Raspberry Pi than the 5.
        case other
    }

    /// The registry's number of this connection.
    let id: UInt64
    /// The port. It stays the same while the board comes and goes.
    let place: Int
    let state: State
    /// Such as BCM2712D0.
    let chip: String

    /// - Parameter serialIndex: the number of the text with its serial number. rpiboot tells the two states of the same product apart by it.
    static func state(product: Int, serialIndex: Int) -> State? {
        switch product {
        case Drive.boardProduct: .offering
        case 0x2712: [0, 3].contains(serialIndex) ? .waiting : .asking
        case 0x2711, 0x2763, 0x2764: .other
        default: nil
        }
    }
}

/// Where Raspberry Pis are looked for. Another one only in tests.
nonisolated protocol PiPorts: Sendable {
    func devices() -> [PiDevice]
    func open(_ device: PiDevice) async throws -> any PiLink
}

/// This Mac's USB ports.
nonisolated struct USBPorts: PiPorts {
    private static let kind = "IOUSBHostDevice"

    static var matching: CFDictionary? {
        guard let matching = IOServiceMatching(kind) as NSMutableDictionary? else { return nil }
        matching["IOPropertyMatch"] = ["idVendor": Drive.boardVendor]
        return matching
    }

    func devices() -> [PiDevice] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, Self.matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var devices: [PiDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func number(_ key: String) -> Int? { IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue() as? Int }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, let product = number("idProduct"), let state = PiDevice.state(product: product, serialIndex: number("iSerialNumber") ?? 0) else { continue }
            let name = IORegistryEntryCreateCFProperty(service, "USB Product Name" as CFString, nil, 0)?.takeRetainedValue() as? String ?? ""
            devices.append(PiDevice(id: id, place: number("locationID") ?? 0, state: state, chip: name.prefixMatch(of: /BCM[0-9]{4}[A-Z0-9]*/).map { String($0.output) } ?? ""))
        }
        return devices
    }

    func open(_ device: PiDevice) async throws -> any PiLink {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(device.id))
        guard service != 0 else { throw PiLinkProblem.gone }
        defer { IOObjectRelease(service) }
        // macOS makes the interface a moment after the device
        for attempt in 0..<20 {
            if let link = try USBLink(device: service) { return link }
            if attempt == 10 { try? IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil).__configure(withValue: 1, matchInterfaces: true) }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PiLinkProblem.refused("macOS doesn’t offer its interface.")
    }

    /// The board's one interface for programs, with macOS's own calls. No driver of macOS's takes it, so no rights of an administrator are needed.
    private final class USBLink: PiLink, @unchecked Sendable {
        private let interface: IOUSBHostInterface, pipe: IOUSBHostPipe

        /// Nil: the interface isn't there yet.
        init?(device: io_service_t) throws {
            var iterator: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &iterator) == KERN_SUCCESS else { throw PiLinkProblem.gone }
            defer { IOObjectRelease(iterator) }
            var found: (service: io_service_t, number: Int)?
            while case let child = IOIteratorNext(iterator), child != 0 {
                let number = IORegistryEntryCreateCFProperty(child, "bInterfaceNumber" as CFString, nil, 0)?.takeRetainedValue() as? Int
                // With two of them, the second one is for programs
                if IOObjectConformsTo(child, "IOUSBHostInterface") != 0, let number, number >= found?.number ?? 0 {
                    if let found { IOObjectRelease(found.service) }
                    found = (child, number)
                } else { IOObjectRelease(child) }
            }
            guard let found else { return nil }
            defer { IOObjectRelease(found.service) }
            do {
                interface = try IOUSBHostInterface(__ioService: found.service, options: [], queue: nil, interestHandler: nil)
                pipe = try interface.copyPipe(withAddress: found.number == 0 ? 1 : 3)
            } catch { throw Self.problem(error) }
        }

        deinit { interface.destroy() }

        func announce(_ bytes: Int) throws(PiLinkProblem) { try request(0x40, bytes, nil, 1) }

        func ask(_ bytes: Int) throws(PiLinkProblem) -> Data {
            guard let data = NSMutableData(length: bytes) else { throw .silent }
            // Short, so that Cancel is heard
            let count = try request(0xC0, bytes, data, 5)
            return Data(data as Data).prefix(count)
        }

        func send(_ data: Data) throws(PiLinkProblem) {
            for start in stride(from: 0, to: data.count, by: PiStarter.piece) {
                let piece = NSMutableData(data: data.subdata(in: data.startIndex + start..<data.startIndex + min(start + PiStarter.piece, data.count)))
                var sent = 0
                do { try pipe.__sendIORequest(with: piece, bytesTransferred: &sent, completionTimeout: 5) } catch { throw Self.problem(error) }
                // Half a piece can't be mended: the board counts
                guard sent == piece.length else { throw .gone }
            }
        }

        /// The number of bytes stands in the two fields that are free in a request of a maker's own.
        @discardableResult private func request(_ type: UInt8, _ bytes: Int, _ data: NSMutableData?, _ seconds: TimeInterval) throws(PiLinkProblem) -> Int {
            let request = IOUSBDeviceRequest(bmRequestType: type, bRequest: 0, wValue: UInt16(bytes & 0xFFFF), wIndex: UInt16(bytes >> 16 & 0xFFFF), wLength: UInt16(data?.length ?? 0))
            var count = 0
            do { try interface.__send(request, data: data, bytesTransferred: &count, completionTimeout: seconds) } catch { throw Self.problem(error) }
            return count
        }

        private static func problem(_ error: any Error) -> PiLinkProblem {
            switch IOReturn(truncatingIfNeeded: (error as NSError).code) {
            case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnNotResponding, kIOReturnAborted, kIOReturnOffline: .gone
            case kIOReturnNotPermitted, kIOReturnNotPrivileged, kIOReturnExclusiveAccess: .refused(error.localizedDescription)
            default: .silent
            }
        }
    }
}

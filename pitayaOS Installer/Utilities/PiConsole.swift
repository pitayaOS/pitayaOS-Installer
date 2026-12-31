import Darwin
import Foundation
import IOKit
import IOKit.serial

/// The console of the small Linux that the app started on a Raspberry Pi. It is there as a serial port beside the drives.
/// Whoever is there is root on the board, so only the commands of this file go in: no text of the user's, no name of a file.
nonisolated final class PiConsole: @unchecked Sendable {
    struct Failure: LocalizedError, Equatable { let errorDescription: String? }

    private let port: Int32
    private var rest = Data()

    /// The serial port that hangs on the board's own USB device. Nil: there is none.
    static func path() -> String? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var paths: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func number(_ key: String) -> Int? { IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, nil, IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? Int }
            if number("idVendor") == 0x0A5C, number("idProduct") == 0x0104, let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, nil, 0)?.takeRetainedValue() as? String { paths.append(path) }
        }
        return paths.count == 1 ? paths[0] : nil
    }

    init(path: String) throws {
        port = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard port >= 0 else { throw Failure(errorDescription: "The Raspberry Pi’s console couldn’t be opened: \(String(cString: strerror(errno))).") }
        var settings = termios()
        guard ioctl(port, TIOCEXCL) == 0, tcgetattr(port, &settings) == 0 else { Darwin.close(port); throw Failure(errorDescription: "The Raspberry Pi’s console is in use.") }
        cfmakeraw(&settings)
        settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&settings, speed_t(B115200))
        tcsetattr(port, TCSANOW, &settings)
    }

    deinit { Darwin.close(port) }

    /// Logs in, which happens by itself, and makes it quiet: what comes back from now on are answers only.
    func begin() async throws {
        try write("\n")
        try await Task.sleep(for: .seconds(1))
        // The sum isn't in what is typed, so an echo isn't taken for the answer
        try write("stty -echo; PS1=; PS2=; echo PITAYA-$((40+2))\n")
        _ = try await read(until: "PITAYA-42\n", seconds: 20)
    }

    /// The whole chip, read once, with its sum from the board to compare.
    func readFlash() async throws -> Data {
        try await run("rm -f /tmp/pitaya.bin; flashrom -p linux_spi:dev=/dev/spidev10.0 -r /tmp/pitaya.bin > /tmp/pitaya.log 2>&1", "The Raspberry Pi’s boot chip couldn’t be read.", seconds: 180)
        let sum = try await answer("sha256sum < /tmp/pitaya.bin", seconds: 30).prefix(64)
        guard let data = Data(base64Encoded: try await answer("base64 /tmp/pitaya.bin", seconds: 180), options: .ignoreUnknownCharacters), SHA256Text.of(data) == sum else { throw Failure(errorDescription: "The boot chip’s contents didn’t come over whole.") }
        return data
    }

    /// Runs one of our commands, and fails if it does. `words` in it are only numbers and names that were checked.
    func run(_ command: String) async throws { try await run(command, "The Raspberry Pi didn’t do what it was asked for.", seconds: 20) }

    /// Runs a command that takes long, and gives back each line as it comes. It ends if nothing comes for two minutes.
    func lines(of command: String, _ each: (String) throws -> Void) async throws {
        try write("\(command); echo PITAYA-$((40+4))\n")
        do {
            while true {
                let line = try await read(until: "\n", seconds: 120).trimmingCharacters(in: .whitespaces)
                if line == "PITAYA-44" { return }
                try each(line)
            }
        } catch {
            // Control-C: the board would go on for minutes, for nobody
            try? write("\u{3}")
            throw error
        }
    }

    /// What flashrom said last, for the log.
    func log() async throws -> String { try await answer("cat /tmp/pitaya.log", seconds: 20) }

    private func run(_ command: String, _ problem: String, seconds: Double) async throws {
        guard try await answer("\(command); echo \"end $?\"", seconds: seconds).hasSuffix("end 0") else { throw Failure(errorDescription: problem) }
    }

    private func answer(_ command: String, seconds: Double) async throws -> String {
        try write("\(command); echo PITAYA-$((40+3))\n")
        return try await read(until: "PITAYA-43\n", seconds: seconds).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String) throws {
        var data = Data(text.utf8)
        while !data.isEmpty {
            let count = data.withUnsafeBytes { Darwin.write(port, $0.baseAddress, $0.count) }
            if count < 0, errno == EAGAIN { usleep(1000); continue }
            guard count > 0 else { throw Failure(errorDescription: "The Raspberry Pi’s console is gone.") }
            data = Data(data.dropFirst(count))
        }
    }

    private func read(until end: String, seconds: Double) async throws -> String {
        let end = Data(end.utf8), deadline = ContinuousClock.now + .seconds(seconds)
        var buffer = [UInt8](repeating: 0, count: 1 << 16), from = 0
        while true {
            try Task.checkCancellation()
            // What came with the last answer counts first: nothing more may be on its way
            if let found = rest.range(of: end, in: from..<rest.count) {
                defer { rest = Data(rest[found.upperBound...]) }
                return String(decoding: rest[..<found.lowerBound], as: UTF8.self)
            }
            from = max(0, rest.count - end.count)
            let count = Darwin.read(port, &buffer, buffer.count)
            if count > 0 {
                // The console ends its lines with two signs
                rest.append(contentsOf: buffer[..<count].filter { $0 != 13 })
                guard rest.count < 8 << 20 else { throw Failure(errorDescription: "The Raspberry Pi’s console says too much.") }
                continue
            }
            if count == 0 || errno != EAGAIN { throw Failure(errorDescription: "The Raspberry Pi’s console is gone.") }
            guard ContinuousClock.now < deadline else { throw Failure(errorDescription: "The Raspberry Pi’s console doesn’t answer.") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

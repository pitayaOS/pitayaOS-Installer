import Foundation

/// Reads a drive back by another way than its cable.
nonisolated protocol DriveReader: Sendable {
    /// `found`: the place of a stretch in the list, and the checksum of what is on the drive there. They come in any order. An error of `found` ends it.
    func checksums(of stretches: [DriveManifest.Stretch], found: @Sendable (Int, Data) throws -> Void) async throws
}

/// Lets the Raspberry Pi itself read its SSD and compute the checksums: it reads ten times as fast as the USB 2.0 cable carries. This Mac only compares.
/// It uses the console of the small Linux that the app has started there. If anything about that fails, the drive is read over the cable as always.
nonisolated struct PiVerifier: DriveReader {
    /// As Linux calls the drive: nvme0n1. Nothing else ever goes into a command.
    let device: String
    /// Another console and another place only in tests.
    var console: @Sendable () throws -> PiConsole = {
        guard let path = PiConsole.path() else { throw PiConsole.Failure(errorDescription: "The Raspberry Pi has no console.") }
        return try PiConsole(path: path)
    }
    var folder = "/dev"

    init?(device: String) {
        guard device.wholeMatch(of: /nvme[0-9]n1/) != nil else { return nil }
        self.device = device
    }

    /// Its processor has four cores, and one of them computes slower than the SSD reads.
    private static let atOnce = 4

    func checksums(of stretches: [DriveManifest.Stretch], found: @Sendable (Int, Data) throws -> Void) async throws {
        let console = try console(), mebibyte = DriveLayout.mebibyte
        try await console.begin()
        // A few in each line: the console takes no long ones
        try await console.run("rm -f /tmp/pitaya.list")
        for start in stride(from: 0, to: stretches.count, by: 16) {
            let part = stretches.indices[start..<min(start + 16, stretches.count)].map { index in "\(index) \(stretches[index].offset / mebibyte) \((stretches[index].count + mebibyte - 1) / mebibyte)" }
            try await console.run("printf '%s\\n' \(part.map { "'\($0)'" }.joined(separator: " ")) >> /tmp/pitaya.list")
        }
        // What was written has to come from the drive, and not from the board's memory: so all of it is let go first, and then read past it
        let one = "echo \"SUM $0 $(dd if=\(folder)/\(device) bs=1048576 iflag=direct skip=$1 count=$2 2>/dev/null | sha256sum | cut -c1-64)\""
        var missing = Set(stretches.indices)
        try await console.lines(of: "sync; echo 3 2>/dev/null > /proc/sys/vm/drop_caches; xargs -P \(Self.atOnce) -n 3 sh -c '\(one)' < /tmp/pitaya.list") { line in
            let words = line.split(separator: " ")
            guard words.count == 3, words[0] == "SUM", let index = Int(words[1]), missing.contains(index), let sum = Data(hex: words[2]), sum.count == 32 else { return }
            missing.remove(index)
            try found(index, sum)
        }
        guard missing.isEmpty else { throw PiConsole.Failure(errorDescription: "The Raspberry Pi hasn’t read all of its drive.") }
    }
}

nonisolated extension Data {
    /// From "00ff". Nil if it is something else.
    init?(hex: some StringProtocol) {
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        func value(_ digit: UInt8) -> UInt8? {
            switch digit {
            case 48...57: digit - 48
            case 97...102: digit - 87
            default: nil
            }
        }
        self.init(capacity: digits.count / 2)
        for at in stride(from: 0, to: digits.count, by: 2) {
            guard let high = value(digits[at]), let low = value(digits[at + 1]) else { return nil }
            append(high << 4 | low)
        }
    }
}

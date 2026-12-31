import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import pitayaOS_Installer

/// The Raspberry Pi reads its SSD itself. In its place a shell of this Mac sits at the other end of a console, and a file is the drive.
/// One after the other: on this Mac all played boards have the same /tmp.
@Suite(.serialized) struct PiVerifierTests {
    /// A console with a shell behind it. It ends with this object.
    private final class PlayedConsole: Sendable {
        let path: String
        private let shell: Process, end: FileHandle

        init(startsShell: Bool = true) throws {
            var board: Int32 = -1, mac: Int32 = -1, name = [CChar](repeating: 0, count: 128)
            try #require(openpty(&board, &mac, &name, nil, nil) == 0)
            // Raw from the beginning, or the first line would be echoed back to the shell
            var settings = termios()
            tcgetattr(mac, &settings); cfmakeraw(&settings); tcsetattr(mac, TCSANOW, &settings)
            path = String(cString: name)
            end = FileHandle(fileDescriptor: board, closeOnDealloc: true)
            shell = Process()
            shell.executableURL = URL(filePath: "/bin/bash")
            shell.arguments = ["--norc", "-s"]
            shell.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            (shell.standardInput, shell.standardOutput, shell.standardError) = (end, end, FileHandle.nullDevice)
            if startsShell { try shell.run() }
            // The other end stays open, or everything would be over before the test opens it
            keep = FileHandle(fileDescriptor: mac, closeOnDealloc: true)
        }
        private let keep: FileHandle
        func stop() { if shell.isRunning { shell.terminate() } }
    }

    private func drive(_ count: Int) throws -> (folder: URL, data: Data) {
        let folder = URL.temporaryDirectory.appending(path: "board-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var data = Data(count: count)
        for at in stride(from: 0, to: count, by: 4099) { data[at] = UInt8(truncatingIfNeeded: at &* 31 >> 7) }
        try data.write(to: folder.appending(path: "nvme0n1"))
        return (folder, data)
    }

    private func stretches(_ data: Data, _ ends: [Int]) -> [DriveManifest.Stretch] {
        zip([1] + ends.dropLast(), ends).map { start, end in
            let range = start << 20..<min(end << 20, data.count)
            return .init(isZero: false, offset: Int64(range.lowerBound), count: Int64(range.count), checksum: Data(SHA256.hash(data: data[range])))
        }
    }

    private func verifier(_ console: PlayedConsole, _ folder: URL) throws -> PiVerifier {
        var verifier = try #require(PiVerifier(device: "nvme0n1"))
        verifier.console = { try PiConsole(path: console.path) }
        verifier.folder = folder.path
        return verifier
    }

    /// The same pieces as the writer has, many of them, and a last one that ends in the middle of a MiB, as on a real drive.
    @Test func theSumsAreThoseOfTheDrive() async throws {
        let (folder, data) = try drive(60 << 20 + 90_112); defer { try? FileManager.default.removeItem(at: folder) }
        let console = try PlayedConsole(); defer { console.stop() }
        let all = stretches(data, Array(2...59) + [61]), found = Mutex<[Int: Data]>([:])
        try await verifier(console, folder).checksums(of: all) { index, sum in found.withLock { $0[index] = sum } }
        #expect(all.count == 59 && all.last.map { $0.count % (1 << 20) } == 90_112)
        #expect(found.withLock { $0 } == Dictionary(uniqueKeysWithValues: all.enumerated().map { ($0, $1.checksum) }))
    }

    /// One byte is enough, and it is said in which piece.
    @Test func aChangedByteIsFound() async throws {
        let (folder, data) = try drive(10 << 20); defer { try? FileManager.default.removeItem(at: folder) }
        let console = try PlayedConsole(); defer { console.stop() }
        let all = stretches(data, [3, 6, 10])
        var changed = data
        changed[4 << 20 + 77] ^= 1
        try changed.write(to: folder.appending(path: "nvme0n1"))
        let wrong = Mutex<Set<Int>>([])
        try await verifier(console, folder).checksums(of: all) { index, sum in if sum != all[index].checksum { wrong.withLock { _ = $0.insert(index) } } }
        #expect(wrong.withLock { $0 } == [1], "\(wrong.withLock { $0 })")
    }

    /// Nothing but the name of an SSD may ever stand in a command for a shell of root.
    @Test func onlyAnSSDIsRead() {
        for name in ["sda", "mmcblk0", "nvme0n1p1", "nvme0n1; reboot", "../nvme0n1", "", "nvme0n1\n", "NVME0N1"] { #expect(PiVerifier(device: name) == nil, "\(name)") }
        #expect(PiVerifier(device: "nvme1n1") != nil)
        #expect(Data(hex: "00ff1a") == Data([0, 255, 26]) && Data(hex: "0") == nil && Data(hex: "0G") == nil && Data(hex: "") == Data())
    }

    @Test func aBoardThatCannotReadIsSaid() async throws {
        let (folder, data) = try drive(4 << 20); defer { try? FileManager.default.removeItem(at: folder) }
        let console = try PlayedConsole(); defer { console.stop() }
        let all = stretches(data, [2, 4])
        try FileManager.default.removeItem(at: folder.appending(path: "nvme0n1"))
        // An empty answer has a checksum, too: that of nothing. It isn't the right one
        let right = Mutex(0)
        try? await verifier(console, folder).checksums(of: all) { index, sum in if sum == all[index].checksum { right.withLock { $0 += 1 } } }
        #expect(right.withLock { $0 } == 0)
    }

    @Test func whoeverStopsIsNotKeptWaiting() async throws {
        let (folder, data) = try drive(20 << 20); defer { try? FileManager.default.removeItem(at: folder) }
        let console = try PlayedConsole(); defer { console.stop() }
        struct Enough: Error {}
        let verifier = try verifier(console, folder), all = stretches(data, Array(2...20)), count = Mutex(0)
        await #expect(throws: Enough.self) { try await verifier.checksums(of: all) { _, _ in if count.withLock({ $0 += 1; return $0 }) == 3 { throw Enough() } } }
        #expect(count.withLock { $0 } == 3)
        // Cancelled while nothing comes
        let mute = try PlayedConsole(startsShell: false), silent = try self.verifier(mute, folder), start = ContinuousClock.now
        let task = Task { try await silent.checksums(of: all) { _, _ in } }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}

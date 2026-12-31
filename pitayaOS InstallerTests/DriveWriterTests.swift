import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import pitayaOS_Installer

/// Writing to a drive. The drive is always the file of a disk image that is attached: no test may ever reach a real one.
/// One after the other: macOS closes and opens volumes for everybody in one row.
@Suite(.serialized) struct DriveWriterTests {
    private static let mebibyte: Int64 = 1 << 20

    private func folder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func noise(_ count: Int) -> Data {
        var random = SystemRandomNumberGenerator()
        return Data((0..<count / 8).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } })
    }

    /// 24 MiB with something in the first and the last one, and a stretch of zeros that has to be written.
    private func image(in folder: URL, size: Int64 = 24 << 20) throws -> DriveImage {
        let url = folder.appending(path: "new.img"), file = try DriveFile(creating: url, size: size)
        let table = try PartitionTable(size: size, sector: 512, partitions: [.init(name: "A", type: DriveLayout.Kind.plain, start: 2 << 20, size: 4 << 20)])
        try file.write(table)
        try file.write(noise(3 << 20), in: table.partitions[0])
        try file.finish()
        return DriveImage(url: url, size: size, manifest: try DriveManifest(file, sector: 512, complete: [0..<Self.mebibyte, 8 << 20..<10 << 20, size - Self.mebibyte..<size]))
    }

    private func isAttached(_ image: AttachedImage) -> Bool {
        let images = Tool.run("/usr/bin/hdiutil", ["info", "-plist"]).flatMap(AttachedImage.plist)?["images"] as? [[String: Any]] ?? []
        return images.contains { item in
            (item["image-path"] as? String).map { URL(filePath: $0).resolvingSymlinksInPath() } == image.url.resolvingSymlinksInPath()
                && (item["system-entities"] as? [[String: Any]])?.contains { $0["dev-entry"] as? String == "/dev/\(image.disk)" } == true
        }
    }

    private func isMounted(_ volume: String) -> Bool {
        let info = Tool.run("/usr/sbin/diskutil", ["info", "-plist", volume]).flatMap(AttachedImage.plist)
        return (info?["MountPoint"] as? String)?.isEmpty == false
    }

    /// A drive with old contents everywhere and a volume that macOS has opened.
    private func onDrive(in folder: URL, size: Int64 = 24 << 20, _ work: (Drive, DiskTools) async throws -> Void) async throws -> Data {
        let url = folder.appending(path: "old.img"), tools = DiskTools(log: folder.appending(path: "log")), file = try DriveFile(creating: url, size: size)
        try file.write(noise(Int(size)), in: .init(name: "", type: UUID(), start: 0, size: size))
        try file.write(PartitionTable(size: size, sector: 512, partitions: [.init(name: "Old", type: DriveLayout.Kind.plain, start: Self.mebibyte, size: 20 << 20)]))
        try file.finish()
        let attached = try await AttachedImage.attach(url, readOnly: false, tools: tools)
        do {
            try #require(Tool.run("/sbin/newfs_msdos", ["-v", "OLD", "/dev/r" + attached.partition(1)]) != nil)
            _ = Tool.run("/usr/sbin/diskutil", ["mount", "nobrowse", attached.partition(1)])
            try #require(isMounted(attached.partition(1)))
            try await work(Drive(id: 7, bsdName: attached.disk, name: "Old", size: size, blockSize: 512, problem: nil, icon: nil), tools)
        } catch {
            if isAttached(attached) { try? await attached.detach() }
            throw error
        }
        // A finished one is ejected already, and then macOS may have given its number to somebody else's drive
        if isAttached(attached) { try await attached.detach() }
        return try Data(contentsOf: url)
    }

    @Test func driveIsWrittenAndEjected() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder)
        let result = try await onDrive(in: folder) { drive, tools in
            let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            // Its volumes are closed, and nobody can open them while it is held
            #expect(!isMounted("\(drive.bsdName)s1"))
            let mount = Tool.run("/usr/sbin/diskutil", ["mount", "\(drive.bsdName)s1"])
            #expect(mount == nil)

            try await hold.write(image) { share in Task { @MainActor in #expect((0...1).contains(share)) } }


            await hold.release(.finished)
            #expect(Tool.run("/usr/sbin/diskutil", ["info", drive.bsdName]) == nil, "it is ejected")
        }
        let wanted = try Data(contentsOf: image.url)
        for stretch in image.manifest.stretches { #expect(result[stretch.offset..<stretch.end] == wanted[stretch.offset..<stretch.end], "at \(stretch.offset)") }
        // What the image has no word about stays
        #expect(result[12 << 20..<13 << 20] != wanted[12 << 20..<13 << 20])
    }

    /// Ended in the middle: nothing on the drive counts any more, and nothing looks finished.
    /// What people have on their drives: nothing of its old order may be left, neither at the beginning nor at the end, whatever wrote it.
    @Test(arguments: ["Raspberry Pi OS", "empty", "old table at the end", "Linux without partitions", "encrypted"]) func oldOrderIsGone(_ what: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder), size: Int64 = 24 << 20, url = folder.appending(path: "old.img"), tools = DiskTools(log: folder.appending(path: "log"))
        let whole = PartitionTable.Partition(name: "", type: UUID(), start: 0, size: size), old = try DriveFile(creating: url, size: size)
        func number(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var start = Data(count: 2 << 20)
        // ext4 has its mark 1,080 bytes behind the beginning of its partition
        func ext4(_ at: Int) { start.replaceSubrange(at + 1080..<at + 1082, with: [0x53, 0xEF]) }
        switch what {
        case "Raspberry Pi OS":
            // Two entries in an old table: the small FAT, then Linux
            for (index, entry) in [(0x0C, 2048, 1024), (0x83, 3072, 20_000)].enumerated() { start.replaceSubrange(446 + 16 * index..<462 + 16 * index, with: Data([0, 0, 0, 0, UInt8(entry.0), 0, 0, 0]) + number(UInt32(entry.1)) + number(UInt32(entry.2))) }
            start.replaceSubrange(510..<512, with: [0x55, 0xAA]); ext4(3072 * 512)
        case "Linux without partitions": ext4(0)
        case "encrypted": start.replaceSubrange(0..<8, with: Data("LUKS".utf8) + Data([0xBA, 0xBE, 0, 2]))
        default: break
        }
        if what == "old table at the end" { try old.write(PartitionTable(size: size, sector: 512, partitions: [.init(name: "Old", type: DriveLayout.Kind.plain, start: 4 << 20, size: 8 << 20)])) }
        try old.write(start, in: whole)
        try old.finish()
        let attached = try await AttachedImage.attach(url, readOnly: false, tools: tools)
        do {
            let drive = Drive(id: 7, bsdName: attached.disk, name: "Old", size: size, blockSize: 512, problem: nil, icon: nil), hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            try await hold.write(image) { _ in }
            await hold.release(.finished)
        } catch {
            if isAttached(attached) { try? await attached.detach() }
            throw error
        }
        if isAttached(attached) { try await attached.detach() }
        let new = try Data(contentsOf: url), wanted = try Data(contentsOf: image.url)
        for stretch in image.manifest.stretches { #expect(new[Int(stretch.offset)..<Int(stretch.end)] == wanted[Int(stretch.offset)..<Int(stretch.end)]) }
        // Both copies of the table are the new one's, and the old first sector is gone
        #expect(new.prefix(1 << 20) == wanted.prefix(1 << 20) && new.suffix(33 * 512) == wanted.suffix(33 * 512))
    }

    @Test func unfinishedDriveDoesNotStart() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder)
        // An error while the image is read, behind the first stretches
        try FileHandle(forWritingTo: image.url).truncate(atOffset: 5 << 20)
        let half = DriveImage(url: image.url, size: image.size, manifest: image.manifest)
        let result = try await onDrive(in: folder) { drive, tools in
            let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            await #expect(throws: DriveHold.Failure.self, "the file is shorter than the drive") { try await hold.write(half) { _ in } }
            // The same length again, but other contents than its list says: seen when they are compared
            try FileHandle(forWritingTo: image.url).truncate(atOffset: UInt64(image.size))
            await #expect(throws: DriveHold.Failure.self) { try await hold.write(half) { _ in } }
            await hold.release(.incomplete)
        }
        #expect(result.prefix(1 << 20).allSatisfy { $0 == 0 })
    }

    /// Whoever skips the reading back gets a drive that is whole all the same: only nobody has looked at it.
    @Test func verifyingCanBeSkipped() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder), shares = Mutex<[Double]>([]), isWanted = Mutex(false)
        let result = try await onDrive(in: folder) { drive, tools in
            let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            // Asked for already while it is being written: that has to go on to its end
            let isVerified = try await hold.write(image) { isWanted.withLock { $0 = true } } skip: { isWanted.withLock { $0 } } progress: { share in shares.withLock { $0.append(share) } }
            #expect(!isVerified)
            await hold.release(.finished)
        }
        let wanted = try Data(contentsOf: image.url)
        for stretch in image.manifest.stretches { #expect(result[Int(stretch.offset)..<Int(stretch.end)] == wanted[Int(stretch.offset)..<Int(stretch.end)]) }
        #expect(shares.withLock { $0.contains(0.5) && $0.last == 1 && !$0.contains { $0 > 0.5 && $0 < 1 } })
        #expect(try String(contentsOf: folder.appending(path: "log"), encoding: .utf8).contains("NOT VERIFIED"))
    }

    /// Plays the board: its checksums are right, wrong at one place, or it gives up in the middle.
    private struct PlayedReader: DriveReader {
        enum Way { case right, wrong, givesUp, isSlow }
        let way: Way
        func checksums(of stretches: [DriveManifest.Stretch], found: @Sendable (Int, Data) throws -> Void) async throws {
            for (index, stretch) in stretches.enumerated().reversed() {
                if way == .givesUp, index == 0 { throw PiConsole.Failure(errorDescription: "gone") }
                if way == .isSlow { try await Task.sleep(for: .seconds(60)) }
                try found(index, way == .wrong && index == 1 ? Data(count: 32) : stretch.checksum)
            }
        }
    }

    /// The Raspberry Pi reads its own SSD. If it can't, the cable does it as always; if it finds something wrong, the drive must not start.
    @Test func theBoardReadsItsDrive() async throws {
        func run(_ way: PlayedReader.Way, skips: Bool = false) async throws -> (isVerified: Bool?, log: String, begins: Data) {
            let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
            let image = try image(in: folder), isVerified = Mutex<Bool?>(nil)
            let result = try await onDrive(in: folder) { drive, tools in
                let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
                do {
                    let answer = try await hold.write(image, reader: PlayedReader(way: way), skip: { skips }) { _ in }
                    isVerified.withLock { $0 = answer }
                    await hold.release(.finished)
                } catch is DriveHold.Failure { await hold.release(.incomplete) }
            }
            return (isVerified.withLock { $0 }, try String(contentsOf: folder.appending(path: "log"), encoding: .utf8), result.prefix(1 << 20))
        }
        let right = try await run(.right), wrong = try await run(.wrong), given = try await run(.givesUp), start = ContinuousClock.now, skipped = try await run(.isSlow, skips: true)
        #expect(right.isVerified == true && right.log.contains("by the Raspberry Pi") && right.begins.contains { $0 != 0 })
        #expect(wrong.isVerified == nil && wrong.log.contains("DIFFERENT") && wrong.begins.allSatisfy { $0 == 0 })
        #expect(given.isVerified == true && given.log.contains("over the cable") && given.log.contains("Read back from") && given.begins.contains { $0 != 0 })
        #expect(skipped.isVerified == false && skipped.begins.contains { $0 != 0 } && ContinuousClock.now - start < .seconds(40))
    }

    @Test func cancelledDriveDoesNotStart() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder)
        let result = try await onDrive(in: folder) { drive, tools in
            let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            let (steps, continuation) = AsyncStream.makeStream(of: Double.self)
            let task = Task { defer { continuation.finish() }; try await hold.write(image) { continuation.yield($0) } }
            for await _ in steps { break }
            task.cancel()
            do { try await task.value; Issue.record("it went on to the end") } catch { #expect(error is CancellationError) }
            await hold.release(.incomplete)
        }
        #expect(result.prefix(1 << 20).allSatisfy { $0 == 0 })
    }

    /// Another drive in its place, another size, or none at all: nothing is written, and the volume comes back.
    @Test func otherDrivesAreLeftAlone() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let image = try image(in: folder)
        let result = try await onDrive(in: folder) { drive, tools in
            await #expect(throws: DriveHold.Failure.self) { _ = try await DriveHold.take(drive, tools: tools, isStill: { _ in false }) }
            // By the app's own rule a disk image is never one of the drives
            await #expect(throws: DriveHold.Failure.self) { _ = try await DriveHold.take(drive, tools: tools) }
            let larger = Drive(id: 7, bsdName: drive.bsdName, name: "Old", size: drive.size + 512, blockSize: 512, problem: nil, icon: nil)
            await #expect(throws: DriveHold.Failure.self) { _ = try await DriveHold.take(larger, tools: tools, isStill: { _ in true }) }
            #expect(isMounted("\(drive.bsdName)s1"))
            // It is swapped between the taking and the writing
            let asked = Counter(), hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in await asked.next() <= 2 })
            await #expect(throws: DriveHold.Failure.self) { try await hold.write(image) { _ in } }
            await hold.release(.untouched)
        }
        #expect(!result.prefix(512).allSatisfy { $0 == 0 } && result[512..<520] == Data("EFI PART".utf8))
    }

    private actor Counter { private var count = 0; func next() -> Int { count += 1; return count } }

    /// An older installer is on it, with APFS containers that macOS shows as disks of their own.
    @Test func driveWithContainers() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let size: Int64 = 64 << 20, image = try image(in: folder, size: size)
        let result = try await onDrive(in: folder, size: size) { drive, tools in
            _ = Tool.run("/usr/sbin/diskutil", ["partitionDisk", drive.bsdName, "GPT", "APFS", "Inside", "0"])
            #expect(String(decoding: Tool.run("/usr/sbin/diskutil", ["list", drive.bsdName]) ?? Data(), as: UTF8.self).contains("Apple_APFS"))
            let hold = try await DriveHold.take(drive, tools: tools, isStill: { _ in true })
            try await hold.write(image) { _ in }
            await hold.release(.finished)
        }
        #expect(result.prefix(1 << 20) == (try Data(contentsOf: image.url)).prefix(1 << 20))
    }

    /// The way in which authopen hands over a file, with this program at both ends.
    @Test func openFileIsReceived() throws {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0); defer { ends.forEach { close($0) } }
        let file = open("/etc/hosts", O_RDONLY); defer { close(file) }
        var control = Data(count: 16), byte: UInt8 = 0
        control.write(UInt32(16), at: 0); control.write(UInt32(bitPattern: SOL_SOCKET), at: 4); control.write(UInt32(SCM_RIGHTS), at: 8); control.write(UInt32(bitPattern: file), at: 12)
        let sent = control.withUnsafeMutableBytes { control in
            withUnsafeMutablePointer(to: &byte) { byte in
                var part = iovec(iov_base: byte, iov_len: 1)
                return withUnsafeMutablePointer(to: &part) { part in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: part, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: 16, msg_flags: 0)
                    return sendmsg(ends[1], &message, 0)
                }
            }
        }
        #expect(sent == 1)
        let received = try #require(Permission.received(from: ends[0])); defer { close(received) }
        var one = stat(), two = stat()
        #expect(received != file && fstat(file, &one) == 0 && fstat(received, &two) == 0 && one.st_ino == two.st_ino && one.st_dev == two.st_dev)
        // It ends without sending one, as after "Cancel"
        shutdown(ends[1], SHUT_RDWR)
        #expect(Permission.received(from: ends[0]) == nil)
    }
}

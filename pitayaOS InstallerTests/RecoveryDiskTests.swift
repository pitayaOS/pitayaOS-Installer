import Compression
import CryptoKit
import Foundation
import Testing
@testable import pitayaOS_Installer

// All of it is made up here, in the forms that Apple uses.

private func withFolder<Result>(_ work: (URL) async throws -> Result) async throws -> Result {
    let folder = URL.temporaryDirectory.appending(path: "recovery-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await work(folder)
}

/// Bytes that can't be compressed, but are the same each time.
private func noise(_ count: Int) -> Data {
    var state: UInt64 = 88_172_645_463_325_252, data = Data(capacity: count + 8)
    while data.count < count {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        withUnsafeBytes(of: state) { data.append(contentsOf: $0) }
    }
    return data.prefix(count)
}

// Little-endian and big-endian numbers, and the parts of a file one behind the other. With + in long sums the compiler takes minutes
nonisolated private func little16(_ value: Int) -> Data { withUnsafeBytes(of: UInt16(value).littleEndian) { Data($0) } }
nonisolated private func little32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
nonisolated private func little64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
nonisolated private func big32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
nonisolated private func big64(_ value: Int) -> Data { withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) } }
nonisolated private func text(_ value: String) -> Data { Data(value.utf8) }
nonisolated private func zeros(_ count: Int) -> Data { Data(count: count) }
nonisolated private func join(_ parts: Data...) -> Data { Data(parts.joined()) }

nonisolated private extension Data {
    func encoded(_ algorithm: compression_algorithm) -> Data {
        var result = Data(count: count + 4096)
        let done = result.withUnsafeMutableBytes { output in
            withUnsafeBytes { compression_encode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, output.count, $0.bindMemory(to: UInt8.self).baseAddress!, $0.count, nil, algorithm) }
        }
        return Data(result.prefix(done))
    }
}

struct InstallerPackageTests {
    private static let manifest = plist(build: "25X1", digests: [Data(repeating: 7, count: 48), Data(repeating: 7, count: 48)])

    private static func plist(build: String, digests: [Data]) -> Data {
        let identities: [[String: Any]] = digests.map { ["Info": ["DeviceClass": "VMA2macOSAP"], "Manifest": ["BaseSystem": ["Digest": $0]]] } + [["Info": ["DeviceClass": "j1ap"], "Manifest": ["BaseSystem": ["Digest": Data(count: 48)]]]]
        return try! PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build, "BuildIdentities": identities] as [String: Any], format: .xml, options: 0)
    }

    /// With `large`, the numbers stand where an archive of more than 4 GB has them.
    private static func zip(_ entries: [(name: String, contents: Data, packed: Bool)], large: Bool) -> Data {
        var file = Data(), list = Data()
        for entry in entries {
            let stored = entry.packed ? entry.contents.encoded(COMPRESSION_ZLIB) : entry.contents, start = file.count, name = text(entry.name), method = little16(entry.packed ? 8 : 0), crc = little32(entry.contents.crc32())
            func size(_ value: Int) -> Data { little32(large ? UInt32.max : UInt32(value)) }
            let sizes = join(size(stored.count), size(entry.contents.count)), long = join(little64(UInt64(entry.contents.count)), little64(UInt64(stored.count)), little64(UInt64(start)))
            // A field of another kind comes first
            let extra = large ? join(little16(9), little16(2), zeros(2), little16(1), little16(24), long) : Data()
            file += join(little32(0x0403_4B50), zeros(4), method, zeros(4), crc, sizes, little16(name.count), little16(5), name, zeros(5), stored)
            list += join(little32(0x0201_4B50), zeros(6), method, zeros(4), crc, sizes, little16(name.count), little16(extra.count), zeros(10), size(start), name, extra)
        }
        let start = file.count, count = entries.count
        file += list
        if large {
            let end = file.count, count = little64(UInt64(count))
            file += join(little32(0x0606_4B50), little64(44), zeros(12), count, count, little64(UInt64(list.count)), little64(UInt64(start)))
            file += join(little32(0x0706_4B50), zeros(4), little64(UInt64(end)), little32(1))
        }
        return join(file, little32(0x0605_4B50), zeros(4), little16(count), little16(count), little32(large ? .max : UInt32(list.count)), little32(large ? .max : UInt32(start)), little16(3), text("end"))
    }

    @Test(arguments: [false, true]) func readsAnArchive(large: Bool) async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "a.zip"), body = noise(5000)
            try Self.zip([("a/list", Self.manifest, true), ("a/body", body, false)], large: large).write(to: url)
            let archive = try ZipArchive(PlacedFile(reading: url)), place = try archive.place(of: "a/body")
            #expect(try archive.contents(of: "a/list") == Self.manifest)
            #expect(try archive.contents(of: "a/body") == body)
            #expect(try archive.file.read(at: place.lowerBound, count: place.count) == body)
            #expect(throws: (any Error).self) { try archive.place(of: "a/list") }
            #expect(throws: (any Error).self) { try archive.contents(of: "a") }
        }
    }

    /// Whatever is wrong with the file: an error, never a crash.
    @Test func damagedArchivesAreRefused() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "a.zip"), whole = Self.zip([("a", Self.manifest, true), ("b", noise(300), false)], large: true)
            for length in stride(from: 0, to: whole.count, by: 7) {
                try whole.prefix(length).write(to: url)
                #expect(throws: (any Error).self) { try ZipArchive(PlacedFile(reading: url)) }
            }
            for place in 0..<whole.count {
                var data = whole
                data[place] ^= 0xFF
                try data.write(to: url)
                if let archive = try? ZipArchive(PlacedFile(reading: url)) {
                    if let found = try? archive.contents(of: "a") { #expect(found == Self.manifest) }
                    if let found = try? archive.contents(of: "b") { #expect(found == noise(300)) }
                }
            }
        }
    }

    @Test func onlyOneArchiveIsTaken() async throws {
        try await withFolder { folder in
            let inside = folder.appending(path: "com_apple_MobileAsset_MacSoftwareUpdate"), archive = Self.zip([("a", Self.manifest, true)], large: false)
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            #expect(throws: InstallerPackage.Failure.self) { try InstallerPackage.archive(on: folder) }
            try archive.write(to: inside.appending(path: "1.zip"))
            #expect(try InstallerPackage.archive(on: folder).contents(of: "a") == Self.manifest)
            try archive.write(to: inside.appending(path: "2.zip"))
            #expect(throws: InstallerPackage.Failure.self) { try InstallerPackage.archive(on: folder) }
        }
    }

    @Test func theListSaysWhichRecovery() throws {
        #expect(try InstallerPackage.build(manifest: Self.manifest) == "25X1")
        #expect(try InstallerPackage.recoveryDigest(manifest: Self.manifest, build: "25X1") == Data(repeating: 7, count: 48))
        #expect(throws: InstallerPackage.Failure.self) { try InstallerPackage.recoveryDigest(manifest: Self.manifest, build: "25X2") }
        for digests in [[], [Data(repeating: 7, count: 48), Data(repeating: 8, count: 48)], [Data(repeating: 7, count: 20)]] {
            #expect(throws: InstallerPackage.Failure.self) { try InstallerPackage.recoveryDigest(manifest: Self.plist(build: "25X1", digests: digests), build: "25X1") }
        }
        #expect(throws: InstallerPackage.Failure.self) { try InstallerPackage.build(manifest: Data("no list".utf8)) }
    }

    // MARK: The disk image

    private static let pieceSize = 4096
    /// 40 sectors: the first two in a table of their own, then raw ones, unused ones and zeros.
    private static let disk = join(noise(512 * 22), zeros(512 * 18))

    private static func image(changing change: (inout Data) -> Void = { _ in }) -> Data {
        func row(_ kind: UInt32, _ sector: Int, _ count: Int, at offset: Int = 0) -> Data { join(big32(kind), zeros(4), big64(sector), big64(count), big64(offset), big64(kind == 1 ? count * 512 : 0)) }
        func table(first: Int, count: Int, start: Int, crc: UInt32, rows: [Data]) -> Data {
            join(text("mish"), zeros(4), big64(first), big64(count), big64(start), zeros(32), big32(2), big32(32), big32(crc), zeros(124), big32(UInt32(rows.count)), Data(rows.joined()))
        }
        // What lies in the unused sectors must neither come to the disk nor count
        let data = join(disk.prefix(512 * 22), Data(repeating: 0xAA, count: 512 * 8)), summed = join(Data(disk[1024..<512 * 22]), zeros(512 * 10))
        var second = table(first: 2, count: 38, start: 1024, crc: summed.crc32(), rows: [row(1, 0, 20), row(0x7FFF_FFFE, 20, 0), row(2, 20, 8, at: 512 * 20), row(0, 28, 10), row(0xFFFF_FFFF, 38, 0)])
        change(&second)
        let tables = [table(first: 0, count: 2, start: 0, crc: disk.prefix(1024).crc32(), rows: [row(1, 0, 2)]), second]
        let entries: [[String: Any]] = tables.map { ["Name": "part", "Data": $0] }
        let list = try! PropertyListSerialization.data(fromPropertyList: ["resource-fork": ["blkx": entries]], format: .xml, options: 0)
        return join(data, list, text("koly"), zeros(212), big64(data.count), big64(list.count), zeros(260), big64(40), zeros(12))
    }

    private static func patch(_ image: Data) -> Data {
        var stream = join(text("pbzx"), big64(pieceSize))
        for start in stride(from: 0, to: image.count, by: pieceSize) {
            let piece = Data(image[start..<min(start + pieceSize, image.count)]), packed = piece.encoded(COMPRESSION_LZMA), stored = packed.count < piece.count ? packed : piece
            stream += join(big64(piece.count), big64(stored.count), stored)
        }
        return join(text("BXDIFF50"), zeros(8), little64(UInt64(image.count)), zeros(8), little64(UInt64(stream.count)), Data(Insecure.SHA1.hash(data: image)), stream)
    }

    /// Unpacks a patch that lies in the middle of a file.
    private static func unpack(_ patch: Data, digest: Data, in folder: URL) async throws -> Data {
        let file = folder.appending(path: UUID().uuidString), output = folder.appending(path: UUID().uuidString)
        try join(zeros(99), patch, Data(repeating: 1, count: 99)).write(to: file)
        try await ReplacementPatch(file: PlacedFile(reading: file), range: 99..<Int64(99 + patch.count)).writeRawDisk(to: output, digest: digest)
        return try Data(contentsOf: output)
    }

    @Test func unpacksTheDisk() async throws {
        try await withFolder { folder in
            let image = Self.image(), patch = Self.patch(image)
            #expect(patch.count < image.count, "some pieces have to be compressed")
            let disk = try await Self.unpack(patch, digest: Data(SHA384.hash(data: image)), in: folder)
            #expect(disk == Self.disk)
            await #expect(throws: InstallerPackage.Failure.self) { try await Self.unpack(patch, digest: Data(count: 48), in: folder) }
        }
    }

    @Test func damagedPatchesAreRefused() async throws {
        try await withFolder { folder in
            let image = Self.image(), patch = Self.patch(image), digest = Data(SHA384.hash(data: image))
            for length in [0, 50, 71, 72, 80, patch.count / 2, patch.count - 1] {
                await #expect(throws: (any Error).self, "\(length) bytes") { try await Self.unpack(patch.prefix(length), digest: digest, in: folder) }
            }
            // One byte at a time: in the head, in the sizes of a piece, in its contents
            for place in Array(0..<90) + Array(stride(from: 90, to: patch.count, by: 251)) {
                var data = patch
                data[place] ^= 0xFF
                if let disk = try? await Self.unpack(data, digest: digest, in: folder) { #expect(disk == Self.disk, "byte \(place)") }
            }
        }
    }

    @Test func wrongTablesAreRefused() throws {
        func map(_ image: Data) throws -> DiskImageMap { try DiskImageMap(size: Int64(image.count)) { try $1 >= 0 && $0 >= 0 && Int($0) + $1 <= image.count ? Data(image[Int($0)..<Int($0) + $1]) : { throw InstallerPackage.Failure(errorDescription: nil) }() } }
        #expect(try map(Self.image()).size == 512 * 40)
        #expect(throws: InstallerPackage.Failure.self) { try map(Self.image { $0[204 + 3] = 5 }) }                     // compressed in some way
        #expect(throws: InstallerPackage.Failure.self) { try map(Self.image { $0[15] = 3 }) }                           // a gap before the table
        #expect(throws: InstallerPackage.Failure.self) { try map(Self.image { $0[204 + 23] = 19 }) }                    // a gap in it
        #expect(throws: InstallerPackage.Failure.self) { try map(Self.image { $0[203] = 200 }) }                        // more rows than there are
        #expect(throws: InstallerPackage.Failure.self) { try map(Self.image { $0[204 + 24] = 0xFF }) }                  // data at a place that no file has
        for length in stride(from: 0, to: Self.image().count, by: 101) { #expect(throws: InstallerPackage.Failure.self) { try map(Self.image().prefix(length)) } }
    }
}

struct APFSOwnersTests {
    private static let start = 17408
    private static let leaf = 11, owned = "ours"

    /// A block of a sorted list. Keys go forward from the end of its table, values backward from the end of the block.
    private static func node(flags: UInt16, level: UInt16, head: Bool, _ records: [(key: Data, value: Data)]) -> Data {
        var block = Data(count: 4096), row = 56, key = 0, value = 0
        let fixed = flags & 4 != 0, table = records.count * (fixed ? 4 : 8), end = flags & 1 != 0 ? 4056 : 4096
        block.write(flags.littleEndian, at: 32)
        block.write(level.littleEndian, at: 34)
        block.write(UInt32(records.count).littleEndian, at: 36)
        block.write(UInt16(table).littleEndian, at: 42)
        for record in records {
            value += record.value.count
            let numbers = fixed ? [key, value] : [key, record.key.count, value, record.value.count]
            for number in numbers { block.write(UInt16(number).littleEndian, at: row); row += 2 }
            block.replaceSubrange(56 + table + key..<56 + table + key + record.key.count, with: record.key)
            block.replaceSubrange(end - value..<end - value + record.value.count, with: record.value)
            key += record.key.count
        }
        return head ? signed(block) : block
    }

    private static func signed(_ block: Data) -> Data {
        var block = block
        block.write(APFSOwners.checksum(of: block).littleEndian, at: 0)
        return block
    }

    private static func block(_ numbers: [Int: UInt64], mark: String = "") -> Data {
        var block = Data(count: 4096)
        for (place, number) in numbers { block.write(number.littleEndian, at: place) }
        block.replaceSubrange(32..<32 + mark.utf8.count, with: Data(mark.utf8))
        return signed(block)
    }

    private static func inode(_ id: UInt64, mode: UInt16, owner: UInt32, group: UInt32, size: UInt64 = 0) -> (Data, Data) {
        var value = Data(count: 92)
        value.write(owner.littleEndian, at: 72); value.write(group.littleEndian, at: 76); value.write(mode.littleEndian, at: 80)
        // Two fields behind it: a name of 5 bytes, then the size
        if size > 0 { value += join(little16(2), zeros(2), Data([4, 0, 5, 0, 8, 0, 8, 0]), text("name\0"), zeros(3), little64(size)) }
        return (little64(3 << 60 | id), value)
    }

    private static func entry(_ folder: UInt64, _ name: String, _ id: UInt64) -> (Data, Data) {
        (join(little64(9 << 60 | folder), little32(UInt32(name.utf8.count + 1) | 0xABC << 10), text(name + "\0")), join(little64(id), zeros(10)))
    }

    /// A disk with one sealed volume: `ours` belongs to `owner`, the rest to root.
    private static func disk(owner: UInt32 = 99, group: UInt32 = 99, broken: Bool = true) -> Data {
        let link = (join(little64(4 << 60 | 21), little16(21), text("com.apple.fs.symlink\0")), join(little16(2), little16(3), text("to\0")))
        let first = node(flags: 0x1A, level: 0, head: false, [inode(2, mode: 0o040755, owner: 0, group: 0), entry(2, owned, 20), entry(2, "theirs", 21)])
        let second = node(flags: 0x1A, level: 0, head: false, [inode(20, mode: 0o100644, owner: owner, group: group, size: 77), inode(21, mode: 0o120755, owner: 0, group: 99), link])
        // The numbers count from the root's, 5000 here
        let root = node(flags: 0x19, level: 1, head: false, [(little64(0), join(little64(1), Data(SHA256.hash(data: first)))), (little64(1), join(little64(2), Data(SHA256.hash(data: second))))])
        func map(_ places: [(id: UInt64, transaction: UInt64, block: UInt64)]) -> Data { node(flags: 7, level: 0, head: true, places.map { (join(little64($0.id), little64($0.transaction)), join(zeros(8), little64($0.block))) }) }
        func container(_ transaction: UInt64, volumes: UInt64) -> Data { block([16: transaction, 36: 4096 | 20 << 32, 40: 0, 104: 3, 112: 1, 160: volumes, 184: 1026], mark: "NXSB") }
        func full(_ data: Data) -> Data { var data = data; data.write(UInt64(20).littleEndian, at: 40); return signed(data) }
        var seal = block([32: broken ? 1 << 32 | 2 : 2, 40: 128 << 32 | 1, 48: broken ? 6 : 0])
        seal.replaceSubrange(128..<160, with: Data(SHA256.hash(data: root)))
        seal = signed(seal)
        var half = full(container(9, volumes: 19))
        half[2000] = 1   // not written completely: newer, but it must not count
        let volumes = map([(1026, 2, 18), (1026, 7, 6), (1026, 8, 18)]), files = map([(4000, 3, 9), (5000, 3, 10), (5001, 3, 11), (5002, 3, 12)]), volume = block([56: 0x20, 128: 7, 136: 5000, 1024: 4000], mark: "APSB")
        let blocks: [Data] = [full(container(1, volumes: 19)), full(container(3, volumes: 19)), full(container(7, volumes: 4)), half, block([48: 5]), volumes, volume, block([48: 8]), files, seal, root, first, second]
        var disk = Data(count: start + 20 * 4096 + 33 * 512)
        for (index, data) in blocks.enumerated() { disk.replaceSubrange(start + index * 4096..<start + (index + 1) * 4096, with: data) }
        disk.replaceSubrange(512..<520, with: Data("EFI PART".utf8))
        disk.write(UInt64(2).littleEndian, at: 512 + 72); disk.write(UInt32(128).littleEndian, at: 512 + 80); disk.write(UInt32(128).littleEndian, at: 512 + 84)
        disk.replaceSubrange(1024..<1040, with: DriveLayout.Kind.apfs.littleEndianBytes)
        disk.write(UInt64(34).littleEndian, at: 1024 + 32); disk.write(UInt64(34 + 20 * 8 - 1).littleEndian, at: 1024 + 40)
        return disk
    }

    @Test func readsTheSeal() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "disk")
            try Self.disk(broken: true).write(to: url)
            let broken = try APFSOwners(of: url)
            #expect(broken.isSealBroken && broken.brokenIn == 6 && !broken.isUntouched)
            #expect(broken.files == 3 && broken.nobodys == 1 && broken.nodes == 3 && broken.wrongHashes == 0)
            try Self.disk(owner: 0, group: 0, broken: false).write(to: url)
            #expect(try APFSOwners(of: url).isUntouched)
        }
    }

    @Test func listsFiles() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "disk")
            try Self.disk().write(to: url)
            let files = try APFSOwners.files(on: url)
            #expect(Set(files.keys) == [Self.owned, "theirs"])
            #expect(files[Self.owned] == .init(id: 20, mode: 0o100644, owner: 99, group: 99, flags: 0, size: 77, modified: 0))
            #expect(files["theirs"]?.link == "to" && files["theirs"]?.group == 99 && files["theirs"]?.owner == 0)
        }
    }

    /// Two numbers of one file become zero, and nothing else on the disk changes.
    @Test func givesOnlyWhatIsNobodysToRoot() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "disk"), before = Self.disk()
            try before.write(to: url)
            #expect(try APFSOwners.giveToRoot(in: url) == 1)
            let after = try Data(contentsOf: url), changed = before.indices.filter { before[$0] != after[$0] }
            #expect(changed.count == 2 && changed.allSatisfy { before[$0] == 99 && after[$0] == 0 } && changed[1] - changed[0] == 4)
            #expect(try APFSOwners(of: url).nobodys == 0)
            #expect(try APFSOwners.giveToRoot(in: url) == 0)
            #expect(try Data(contentsOf: url) == after)
            for (owner, group) in [(99, 20), (501, 99), (0, 0)] as [(UInt32, UInt32)] {
                try Self.disk(owner: owner, group: group).write(to: url)
                #expect(try APFSOwners.giveToRoot(in: url) == 0)
            }
        }
    }

    @Test func otherDisksAreRefused() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "disk"), whole = Self.disk()
            func refuses(_ data: Data) -> Bool { (try? data.write(to: url)) != nil && (try? APFSOwners(of: url)) == nil }
            var second = whole
            second.replaceSubrange(1152..<1168, with: DriveLayout.Kind.bootContainer.littleEndianBytes)
            #expect(refuses(second), "a boot container")
            var scattered = whole
            scattered.write(UInt32(0x8000_0003).littleEndian, at: Self.start + 104)
            #expect(refuses(scattered))
            for length in [0, 600, 1100, Self.start, Self.start + 3 * 4096, whole.count - 34 * 512] { #expect(refuses(whole.prefix(length)), "\(length) bytes") }
            // The blocks with a checksum of their own: any wrong bit there is seen
            for block in 4..<10 {
                var data = whole
                data[Self.start + block * 4096 + 3000] ^= 1
                #expect(refuses(data), "block \(block)")
            }
        }
    }

    /// In the list of files, a wrong number must not lead out of its block.
    @Test func damagedListsDoNotCrash() async throws {
        try await withFolder { folder in
            let url = folder.appending(path: "disk"), whole = Self.disk()
            for block in 10...12 {
                for place in Array(0..<120) + Array(3900..<4096) {
                    var data = whole
                    data[Self.start + block * 4096 + place] ^= 0xFF
                    try data.write(to: url)
                    if let state = try? APFSOwners(of: url) { #expect(state.wrongHashes > 0 && !state.isUntouched) }
                    _ = try? APFSOwners.files(on: url)
                }
            }
        }
    }
}

struct RecoveryPartitionTests {
    private static let mebibyte: Int64 = 1 << 20

    @Test func holdsTheDiskAndItsChecksums() async throws {
        try await withFolder { folder in
            let disk = folder.appending(path: "disk"), drive = folder.appending(path: "drive"), contents = join(noise(2 << 20), noise(1536)), start = 3 * Self.mebibyte, size = 4 * Self.mebibyte
            try contents.write(to: disk)
            try Data(repeating: 0xEE, count: 10 << 20).write(to: drive)
            let handle = try FileHandle(forUpdating: drive)
            defer { try? handle.close() }
            try await RecoveryPartition.write(disk: disk, to: handle, at: start, size: size)
            #expect(try await RecoveryPartition.check(handle, at: start, size: size, disk: disk) == Int64(contents.count))

            let written = try Data(contentsOf: drive), head = Data(written[3 << 20..<4 << 20])
            #expect(written.count == 10 << 20 && written.prefix(3 << 20).allSatisfy { $0 == 0xEE } && written.dropFirst(7 << 20).allSatisfy { $0 == 0xEE }, "nothing beside the partition")
            #expect(head.prefix(24) == join(text("PIRECOV1"), little64(UInt64(contents.count)), little32(1 << 20), little32(3)))
            #expect(head.read(UInt32.self, at: 24) == CRC32.of(contents.prefix(1 << 20)))
            #expect(head.read(UInt32.self, at: 32) == CRC32.of(contents.suffix(1536)), "only over its real length")
            #expect(head.dropFirst(36).allSatisfy { $0 == 0 })
            #expect(written[4 << 20..<(4 << 20) + contents.count] == contents)
            #expect(written[(4 << 20) + contents.count..<(6 << 20) + 4096].allSatisfy { $0 == 0 }, "the loader reads whole blocks")
        }
    }

    @Test func damageIsSeen() async throws {
        try await withFolder { folder in
            let disk = folder.appending(path: "disk"), drive = folder.appending(path: "drive"), size = 4 * Self.mebibyte
            try noise((1 << 20) + 512).write(to: disk)
            try Data(count: 4 << 20).write(to: drive)
            let handle = try FileHandle(forUpdating: drive)
            defer { try? handle.close() }
            await #expect(throws: RecoveryPartition.Failure.self, "empty") { try await RecoveryPartition.check(handle, at: 0, size: size) }
            try await RecoveryPartition.write(disk: disk, to: handle, at: 0, size: size)
            let file = PlacedFile(handle), bytes = Int64(contentsSize(of: disk))
            for place in [0, 8, 12, 17, 20, 24, 28, 32, Self.mebibyte - 1, Self.mebibyte, Self.mebibyte + bytes - 1] {
                let old = try file.read(at: place, count: 1)
                try file.write(Data([old[0] ^ 0x40]), at: place)
                await #expect(throws: (any Error).self, "byte \(place)") { try await RecoveryPartition.check(handle, at: 0, size: size) }
                try file.write(old, at: place)
            }
            try await RecoveryPartition.check(handle, at: 0, size: size)
            // Right in itself, but another disk
            try noise(1 << 20).write(to: disk)
            await #expect(throws: RecoveryPartition.Failure.self) { try await RecoveryPartition.check(handle, at: 0, size: size, disk: disk) }
        }
    }

    private func contentsSize(of url: URL) -> Int { (try? Data(contentsOf: url).count) ?? 0 }

    @Test func wrongSizesAreRefused() async throws {
        try await withFolder { folder in
            let disk = folder.appending(path: "disk"), drive = folder.appending(path: "drive")
            try Data(repeating: 0xEE, count: 100).write(to: drive)
            let handle = try FileHandle(forUpdating: drive), file = try PlacedFile(creating: disk)
            defer { try? handle.close() }
            // The files are empty, so they take no room. More than 2047 pieces don't fit into the loader's list
            for (bytes, size) in [(0, 4), (1000, 4), (3 << 20 | 512, 4), (2047 << 20 | 512, 4096)] as [(Int64, Int64)] {
                try file.setSize(bytes)
                await #expect(throws: RecoveryPartition.Failure.self, "\(bytes) bytes") { try await RecoveryPartition.write(disk: disk, to: handle, at: 0, size: size << 20) }
            }
            try file.setSize(512)
            await #expect(throws: RecoveryPartition.Failure.self) { try await RecoveryPartition.write(disk: disk, to: handle, at: 100, size: 4 << 20) }
            #expect(try Data(contentsOf: drive) == Data(repeating: 0xEE, count: 100), "nothing was written")
        }
    }

    @Test func hasTheLoadersType() {
        #expect(RecoveryPartition.type.littleEndianBytes == Data("ERIPOCEVRYIMAGE1".utf8))
    }
}

struct RecoveryDiskTests {
    private typealias File = APFSOwners.File
    private static let installer = "Install macOS Test.app"
    private static let apple: [String: File] = [installer: File(id: 20, mode: 0o040755, owner: 0, group: 0, flags: 0, size: 0, modified: 0), "bin": File(id: 21, mode: 0o040755, owner: 0, group: 0, flags: 8, size: 0, modified: 0),
                                                  "bin/ls": File(id: 22, mode: 0o100755, owner: 0, group: 0, flags: 32, size: 0, modified: 5, attributes: ["com.apple.decmpfs": Data([1])])]

    private static func bundle(in folder: URL) throws -> URL {
        let bundle = folder.appending(path: RecoveryDisk.bundleName)
        try FileManager.default.createDirectory(at: bundle.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try Data("info".utf8).write(to: bundle.appending(path: "Contents/Info.plist"))
        try Data("program".utf8).write(to: bundle.appending(path: "Contents/MacOS/driver"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bundle.appending(path: "Contents/MacOS/driver").path)
        return bundle
    }

    /// The disk as it is when everything went well.
    private static func made(_ additions: [String: RecoveryDisk.Addition]) -> [String: File] {
        apple.merging(additions.map { path, addition in
            var file = File(id: 100, mode: addition.mode, owner: 0, group: 0, flags: 0, size: 0, modified: 9, attributes: ["com.apple.provenance": Data(count: 11)])
            if case .file(let data, _) = addition { file = File(id: 100, mode: addition.mode, owner: 0, group: 0, flags: 0, size: UInt64(data.count), modified: 9) }
            if case .link(let target) = addition { file.attributes["com.apple.fs.symlink"] = join(zeros(4), text(target + "\0")) }
            return (path, file)
        }) { old, _ in old }
    }

    @Test func addsExactlyWhatIsNeeded() async throws {
        try await withFolder { folder in
            let additions = try RecoveryDisk.additions(bundle: Self.bundle(in: folder), installer: RecoveryDisk.installer(in: Self.apple))
            let driver = "System/Library/Extensions/BroadcomV3D71MTLDriver.bundle", preferences = "System/Library/Templates/Data/Library/Preferences", support = "\(Self.installer)/Contents/SharedSupport"
            #expect(Set(additions.keys) == [driver, "\(driver)/Contents", "\(driver)/Contents/Info.plist", "\(driver)/Contents/MacOS", "\(driver)/Contents/MacOS/driver",
                                             "\(preferences)/.GlobalPreferences.plist", "\(preferences)/com.apple.installassistant.plist", "\(preferences)/com.apple.PowerManagement.plist", support, "\(support)/SharedSupport.dmg"])
            #expect(additions["\(driver)/Contents/MacOS/driver"] == .file(Data("program".utf8), isProgram: true))
            #expect(additions["\(driver)/Contents/Info.plist"] == .file(Data("info".utf8), isProgram: false))
            #expect(additions["\(support)/SharedSupport.dmg"] == .link(to: InstallSource.linkTarget))
            guard case .file(let display, _) = additions["\(preferences)/.GlobalPreferences.plist"], case .file(let installer, _) = additions["\(preferences)/com.apple.installassistant.plist"] else { Issue.record("no settings"); return }
            #expect(AttachedImage.plist(display) as? [String: Bool] == ["CAEnableIOSurfaceCompression": false, "CAEnableFramebufferCompression": false])
            #expect(AttachedImage.plist(installer) as? [String: Bool] == ["IASkipSFRScan": true])
            #expect(display.prefix(6) == Data("bplist".utf8))
            guard case .file(let power, false) = additions["\(preferences)/com.apple.PowerManagement.plist"] else { Issue.record("the display would go dark"); return }
            #expect(AttachedImage.plist(power) as? [String: [String: Int]] == ["AC Power": ["Display Sleep Timer": 0]])
        }
    }

    @Test func everyDifferenceIsSeen() async throws {
        try await withFolder { folder in
            let additions = try RecoveryDisk.additions(bundle: Self.bundle(in: folder), installer: Self.installer), good = Self.made(additions), link = "\(Self.installer)/Contents/SharedSupport/SharedSupport.dmg"
            func differences(_ change: (inout [String: File]) -> Void) -> [String] { var ours = good; change(&ours); return RecoveryDisk.differences(apple: Self.apple, ours: ours, additions: additions) }
            #expect(differences { _ in }.isEmpty)
            #expect(differences { $0["bin/ls"] = nil } == ["“bin/ls” is missing"])
            #expect(differences { $0["bin/ls"]?.attributes = [:] } == ["“bin/ls” is changed"])
            #expect(differences { $0["bin"] = File(id: 21, mode: 0o040777, owner: 0, group: 0, flags: 8, size: 0, modified: 0) } == ["“bin” is changed"])
            #expect(differences { $0[".fseventsd"] = Self.apple["bin"] } == ["“.fseventsd” doesn’t belong there"])
            #expect(differences { $0[link] = nil } == ["“\(link)” is missing"])
            #expect(differences { $0[link]?.attributes["com.apple.fs.symlink"] = join(zeros(4), text("/Volumes/Other/SharedSupport.dmg")) } == ["“\(link)” is wrong"])
            #expect(differences { $0[link]?.attributes["com.apple.quarantine"] = Data([1]) } == ["“\(link)” is wrong"])
            #expect(differences { $0["\(Self.installer)/Contents/SharedSupport"] = File(id: 100, mode: 0o040755, owner: 99, group: 99, flags: 0, size: 0, modified: 0) }.count == 1)
        }
    }

    @Test func onlyOneInstallerIsTaken() {
        #expect(throws: RecoveryDisk.Failure.self) { try RecoveryDisk.installer(in: [:]) }
        #expect(throws: RecoveryDisk.Failure.self) { try RecoveryDisk.installer(in: Self.apple.merging(["Install macOS Other.app": Self.apple["bin"]!]) { old, _ in old }) }
        #expect(throws: RecoveryDisk.Failure.self) { try RecoveryDisk.installer(in: ["Folder/Install macOS Test.app": Self.apple["bin"]!]) }
    }
}

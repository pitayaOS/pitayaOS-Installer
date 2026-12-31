import Compression
import CryptoKit
import Foundation
import zlib

/// Apple's InstallAssistant.pkg, which has all of macOS in it. From here comes Recovery's disk, as Apple made it.
nonisolated struct InstallerPackage: Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    let url: URL
    /// Such as 25G450. A package of another build is refused.
    let build: String

    /// Writes Apple's Recovery as an untouched raw disk to a new file. If something is wrong with it, no file is left there.
    @concurrent func makeRecovery(at output: URL, tools: DiskTools) async throws {
        guard !FileManager.default.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: output.path]) }
        let unfinished = output.deletingLastPathComponent().appending(path: ".\(output.lastPathComponent)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: unfinished) }
        try await Self.withArchive(of: url, tools: tools) { archive in
            let digest = try Self.recoveryDigest(manifest: archive.contents(of: Self.manifestName), build: build)
            let patch = try ReplacementPatch(file: archive.file, range: archive.place(of: Self.recoveryName))
            try await patch.writeRawDisk(to: unfinished, digest: digest)
        }
        try FileManager.default.moveItem(at: unfinished, to: output)
    }

    /// Apple's file with the full version of this macOS, as it is. Apple's start page looks for it on the boot container, and without it a click on a system there does nothing.
    @concurrent func restoreVersion(tools: DiskTools) async throws -> Data {
        try await Self.withArchive(of: url, tools: tools) { archive in
            let found = try Self.build(manifest: archive.contents(of: Self.manifestName)), data = try archive.contents(of: Self.versionName)
            guard found == build, Self.longVersion(data) != nil else { throw Failure(errorDescription: "Apple’s installation package doesn’t say which version of macOS \(build) it has.") }
            return data
        }
    }

    /// Such as 25.7.450.0.0,0.
    static func longVersion(_ restoreVersion: Data) -> String? {
        guard let version = AttachedImage.plist(restoreVersion)?["RestoreLongVersion"] as? String, version.wholeMatch(of: /[0-9]+(\.[0-9]+){4},[0-9]+/) != nil else { return nil }
        return version
    }

    /// The build of macOS that a package installs.
    @concurrent static func build(of url: URL, tools: DiskTools) async throws -> String {
        try await withArchive(of: url, tools: tools) { try build(manifest: $0.contents(of: manifestName)) }
    }

    // MARK: What Apple's list says

    static let manifestName = "AssetData/boot/BuildManifest.plist"
    static let versionName = "AssetData/boot/RestoreVersion.plist"
    static let recoveryName = "AssetData/payloadv2/basesystem_patches/arm64eBaseSystem.dmg"

    static func build(manifest: Data) throws -> String {
        guard let build = AttachedImage.plist(manifest)?["ProductBuildVersion"] as? String else { throw Failure(errorDescription: "Apple’s installation package doesn’t say which macOS it has.") }
        return build
    }

    /// Apple's SHA-384 of Recovery's disk image, for a Mac in a virtual machine: that is what the board passes for.
    static func recoveryDigest(manifest: Data, build: String) throws -> Data {
        let found = try Self.build(manifest: manifest)
        guard found == build else { throw Failure(errorDescription: "Apple’s installation package has macOS build \(found), but \(build) is needed.") }
        let digests = (AttachedImage.plist(manifest)?["BuildIdentities"] as? [[String: Any]] ?? []).compactMap { identity -> Data? in
            guard ((identity["Info"] as? [String: Any])?["DeviceClass"] as? String)?.lowercased() == "vma2macosap" else { return nil }
            return ((identity["Manifest"] as? [String: Any])?["BaseSystem"] as? [String: Any])?["Digest"] as? Data
        }
        guard let digest = digests.first, Set(digests).count == 1, digest.count == SHA384.byteCount else { throw Failure(errorDescription: "Apple’s installation package doesn’t say clearly which Recovery belongs to it.") }
        return digest
    }

    // MARK: Into the package

    /// The package is a disk image as well: Apple put the end of one behind it. So it can be opened as it is, and nothing has to be unpacked.
    private static func withArchive<Result: Sendable>(of url: URL, tools: DiskTools, _ work: (ZipArchive) async throws -> Result) async throws -> Result {
        // If somebody else has it open, macOS doesn't open it a second time. Then it isn't ours to close
        if let folder = try await mountPoint(of: url, tools: tools) { return try await work(archive(on: folder)) }
        let folder = URL(filePath: "/private/tmp/pitayaOS-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { rmdir(folder.path) }
        // These two go on to their end also if the build is cancelled: what is attached must not stay. Without -noverify macOS would read all 18 GB first; what we take is compared with Apple's sum anyway
        try await Task.detached { try await tools.run(["/usr/bin/hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-noverify", "-mountpoint", folder.path, url.path], or: "Apple’s installation package couldn’t be opened. It may be incomplete.") }.value
        // If another program still has a file on it open, it is closed all the same: nothing was written to it
        let close = { try await Task.detached {
            do { try await tools.run(["/usr/bin/hdiutil", "detach", "-quiet", folder.path], tries: 5, or: "") } catch {
                try await tools.run(["/usr/bin/hdiutil", "detach", "-quiet", "-force", folder.path], tries: 5, or: "Apple’s installation package couldn’t be closed.")
            }
        }.value }
        let result: Result
        do {
            try Task.checkCancellation()
            result = try await work(archive(on: folder))
        } catch {
            try? await close()
            throw error
        }
        try await close()
        return result
    }

    private static func mountPoint(of url: URL, tools: DiskTools) async throws -> URL? {
        let info = AttachedImage.plist(try await tools.read(["/usr/bin/hdiutil", "info", "-plist"], or: "macOS doesn’t say which disk images are open.")), path = url.resolvingSymlinksInPath().path
        let image = (info?["images"] as? [[String: Any]])?.first { ($0["image-path"] as? String).map { URL(filePath: $0).resolvingSymlinksInPath().path } == path }
        return (image?["system-entities"] as? [[String: Any]])?.compactMap { $0["mount-point"] as? String }.first.map { URL(filePath: $0) }
    }

    static func archive(on volume: URL) throws -> ZipArchive {
        let folder = volume.appending(path: "com_apple_MobileAsset_MacSoftwareUpdate")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".zip") && !$0.hasPrefix(".") }
        guard let name = names.first, names.count == 1 else { throw Failure(errorDescription: "Apple’s installation package has \(names.isEmpty ? "no" : "more than one") macOS in it.") }
        return try ZipArchive(PlacedFile(reading: folder.appending(path: name)))
    }
}

/// A file that is read and written at places in it. A place outside of it is an error.
nonisolated final class PlacedFile: Sendable {
    private let descriptor: Int32
    private let isOurs: Bool

    init(reading url: URL) throws { (descriptor, isOurs) = (try Self.open(url, O_RDONLY), true) }
    init(updating url: URL) throws { (descriptor, isOurs) = (try Self.open(url, O_RDWR), true) }
    /// Never replaces a file.
    init(creating url: URL) throws { (descriptor, isOurs) = (try Self.open(url, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW), true) }
    /// The handle stays its owner's, and has to live as long as this. Its own position doesn't matter and doesn't change.
    init(_ handle: FileHandle) { (descriptor, isOurs) = (handle.fileDescriptor, false) }
    deinit { if isOurs { close(descriptor) } }

    private static func open(_ url: URL, _ flags: Int32) throws -> Int32 {
        let descriptor = Darwin.open(url.path, flags | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.init(rawValue: flags & O_ACCMODE == O_RDONLY ? CocoaError.fileReadUnknown.rawValue : CocoaError.fileWriteUnknown.rawValue), userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: Self.error]) }
        return descriptor
    }

    private static var error: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func size() throws -> Int64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.error }
        return info.st_size
    }

    func setSize(_ size: Int64) throws { guard ftruncate(descriptor, size) == 0 else { throw Self.error } }
    /// Brings all that was written to the drive.
    func finish() throws { guard fsync(descriptor) == 0 else { throw Self.error } }

    func read(at place: Int64, count: Int) throws -> Data {
        guard place >= 0, count >= 0 else { throw InstallerPackage.Failure(errorDescription: "A file is damaged: it names a place that doesn’t exist.") }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let got = pread(descriptor, buffer.baseAddress! + done, count - done, place + Int64(done))
                if got < 0, errno == EINTR { continue }
                guard got >= 0 else { throw Self.error }
                guard got > 0 else { throw InstallerPackage.Failure(errorDescription: "A file ends too early. It may be incomplete.") }
                done += got
            }
        }
        return data
    }

    func write(_ data: Data, at place: Int64) throws {
        try data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let put = pwrite(descriptor, buffer.baseAddress! + done, buffer.count - done, place + Int64(done))
                if put < 0, errno == EINTR { continue }
                guard put > 0 else { throw Self.error }
                done += put
            }
        }
    }
}

nonisolated extension Data {
    /// The CRC-32 of zlib, ZIP and Apple's disk images. `crc` is the sum of what comes before.
    func crc32(after crc: UInt32 = 0) -> UInt32 { withUnsafeBytes { UInt32(truncatingIfNeeded: crc32_z(uLong(crc), $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) } }

    /// A number out of a file, as an Int, so that sums of a few of them can't overflow. nil if the place isn't in here, or the number is larger than any file.
    func checked<T: FixedWidthInteger & UnsignedInteger>(_: T.Type, at offset: Int, bigEndian: Bool = false) -> Int? {
        guard offset >= 0, count >= MemoryLayout<T>.size, offset <= count - MemoryLayout<T>.size else { return nil }
        let value = read(T.self, at: offset)
        return Int(exactly: bigEndian ? T(bigEndian: value) : T(littleEndian: value)).flatMap { $0 <= 1 << 48 ? $0 : nil }
    }
}

/// A ZIP archive, also a larger one than 4 GB (ZIP64), as in PKWARE's APPNOTE 6.3. Only its list is read into memory.
nonisolated struct ZipArchive: Sendable {
    static let damaged = InstallerPackage.Failure(errorDescription: "The macOS in Apple’s installation package is damaged or incomplete.")

    private struct Entry: Sendable {
        let method, crc, stored, size, header: Int
    }

    let file: PlacedFile
    private let entries: [String: Entry]
    /// Where the list begins. All contents lie before it.
    private let list: Int64

    init(_ file: PlacedFile) throws {
        self.file = file
        let size = try file.size(), tail = try file.read(at: max(size - 65_557, 0), count: Int(min(size, 65_557)))
        // The end has a comment of any length, so its mark is looked for from behind
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { tail.read(UInt32.self, at: $0).littleEndian == 0x0605_4B50 && tail.checked(UInt16.self, at: $0 + 20) == tail.count - $0 - 22 }),
              var count = tail.checked(UInt16.self, at: end + 10), var length = tail.checked(UInt32.self, at: end + 12), var start = tail.checked(UInt32.self, at: end + 16) else { throw Self.damaged }
        if end >= 20, tail.read(UInt32.self, at: end - 20).littleEndian == 0x0706_4B50 {
            guard let place = tail.checked(UInt64.self, at: end - 12) else { throw Self.damaged }
            let large = try file.read(at: Int64(place), count: 56)
            guard large.read(UInt32.self, at: 0).littleEndian == 0x0606_4B50, let a = large.checked(UInt64.self, at: 32), let b = large.checked(UInt64.self, at: 40), let c = large.checked(UInt64.self, at: 48) else { throw Self.damaged }
            (count, length, start) = (a, b, c)
        }
        guard length <= 256 << 20, Int64(start + length) <= size else { throw Self.damaged }
        let data = try file.read(at: Int64(start), count: length)
        var entries: [String: Entry] = [:], at = 0
        for _ in 0..<count {
            guard data.checked(UInt32.self, at: at) == 0x0201_4B50, let method = data.checked(UInt16.self, at: at + 10), let crc = data.checked(UInt32.self, at: at + 16), var stored = data.checked(UInt32.self, at: at + 20),
                  var size = data.checked(UInt32.self, at: at + 24), let nameLength = data.checked(UInt16.self, at: at + 28), let extraLength = data.checked(UInt16.self, at: at + 30), let commentLength = data.checked(UInt16.self, at: at + 32),
                  var header = data.checked(UInt32.self, at: at + 42), at + 46 + nameLength + extraLength + commentLength <= data.count else { throw Self.damaged }
            let name = String(decoding: data[at + 46..<at + 46 + nameLength], as: UTF8.self)
            // What doesn't fit into 32 bits stands in an extra field, and only that, in this order
            var extra = at + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd, let kind = data.checked(UInt16.self, at: extra), let bytes = data.checked(UInt16.self, at: extra + 2), extra + 4 + bytes <= extraEnd {
                if kind == 1 {
                    var next = extra + 4
                    let fieldEnd = next + bytes
                    func large(_ value: inout Int) throws {
                        guard value == 0xFFFF_FFFF else { return }
                        guard next + 8 <= fieldEnd, let number = data.checked(UInt64.self, at: next) else { throw Self.damaged }
                        (value, next) = (number, next + 8)
                    }
                    try large(&size); try large(&stored); try large(&header)
                }
                extra += 4 + bytes
            }
            guard entries.updateValue(Entry(method: method, crc: crc, stored: stored, size: size, header: header), forKey: name) == nil else { throw Self.damaged }
            at += 46 + nameLength + extraLength + commentLength
        }
        (self.entries, list) = (entries, Int64(start))
    }

    /// Where the contents of an entry lie that isn't compressed.
    func place(of name: String) throws -> Range<Int64> {
        let entry = try entry(name)
        guard entry.method == 0, entry.stored == entry.size else { throw Self.damaged }
        return try place(of: entry)
    }

    /// The contents of a small entry.
    func contents(of name: String) throws -> Data {
        let entry = try entry(name), place = try place(of: entry)
        guard entry.size <= 256 << 20, entry.stored <= 256 << 20 else { throw Self.damaged }
        var data = try file.read(at: place.lowerBound, count: entry.stored)
        switch entry.method {
        case 0: break
        case 8: data = try data.decoded(COMPRESSION_ZLIB, size: entry.size)   // Apple's name for deflate without zlib's head
        default: throw Self.damaged
        }
        guard data.count == entry.size, data.crc32() == UInt32(entry.crc) else { throw Self.damaged }
        return data
    }

    private func entry(_ name: String) throws -> Entry {
        guard let entry = entries[name] else { throw InstallerPackage.Failure(errorDescription: "Apple’s installation package has no “\((name as NSString).lastPathComponent)”.") }
        return entry
    }

    private func place(of entry: Entry) throws -> Range<Int64> {
        let head = try file.read(at: Int64(entry.header), count: 30)
        guard head.checked(UInt32.self, at: 0) == 0x0403_4B50, let name = head.checked(UInt16.self, at: 26), let extra = head.checked(UInt16.self, at: 28) else { throw Self.damaged }
        let start = Int64(entry.header + 30 + name + extra), end = start + Int64(entry.stored)
        guard end <= list else { throw Self.damaged }
        return start..<end
    }
}

nonisolated private extension Data {
    func decoded(_ algorithm: compression_algorithm, size: Int) throws -> Data {
        guard size > 0, !isEmpty else { throw ZipArchive.damaged }
        var result = Data(count: size)
        let done = result.withUnsafeMutableBytes { output in
            withUnsafeBytes { compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, size, $0.bindMemory(to: UInt8.self).baseAddress!, $0.count, nil, algorithm) }
        }
        guard done == size else { throw ZipArchive.damaged }
        return result
    }
}

/// Recovery as it lies in the package: a patch for an older one that replaces all of it. So it needs no older one.
/// A head of 60 bytes, then Apple's pbzx, or pbzm since macOS 27: pieces of 1 MiB, each compressed by itself.
nonisolated struct ReplacementPatch: Sendable {
    private struct Piece: Sendable {
        let place: Int64
        let stored, size: Int
    }

    let size: Int64
    private let file: PlacedFile
    private let sha1: Data
    /// All pieces have this size, but for the last.
    private let pieceSize: Int
    private let pieces: [Piece]
    private let method: compression_algorithm

    /// Up to macOS 26, and from 27 on. Only macOS 27 can unpack the second.
    private static let methods = [Data("pbzx".utf8): COMPRESSION_LZMA, Data("pbzm".utf8): COMPRESSION_LZRAVEN]

    init(file: PlacedFile, range: Range<Int64>) throws {
        guard range.count >= 72 else { throw ZipArchive.damaged }
        let head = try file.read(at: range.lowerBound, count: 72)
        guard head.prefix(8) == Data("BXDIFF50".utf8), head.read(UInt64.self, at: 8) == 0, let size = head.checked(UInt64.self, at: 16), size > 512, head.read(UInt64.self, at: 24) == 0, head.checked(UInt64.self, at: 32) == range.count - 60,
              let method = Self.methods[Data(head[60..<64])], let pieceSize = head.checked(UInt64.self, at: 64, bigEndian: true), (1...64 << 20).contains(pieceSize) else {
            throw InstallerPackage.Failure(errorDescription: "Recovery lies in Apple’s installation package in a way that this app doesn’t know.")
        }
        var pieces: [Piece] = [], at = range.lowerBound + 72, left = size
        while left > 0 {
            if pieces.count % 256 == 0 { try Task.checkCancellation() }
            guard at + 16 <= range.upperBound else { throw ZipArchive.damaged }
            let numbers = try file.read(at: at, count: 16)
            guard numbers.checked(UInt64.self, at: 0, bigEndian: true) == min(pieceSize, left), let stored = numbers.checked(UInt64.self, at: 8, bigEndian: true), (1...min(pieceSize, left)).contains(stored),
                  at + 16 + Int64(stored) <= range.upperBound else { throw ZipArchive.damaged }
            pieces.append(Piece(place: at + 16, stored: stored, size: min(pieceSize, left)))
            at += 16 + Int64(stored)
            left -= min(pieceSize, left)
        }
        guard at == range.upperBound else { throw ZipArchive.damaged }
        guard method != COMPRESSION_LZRAVEN || ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else { throw InstallerPackage.Failure(errorDescription: "Only a Mac with macOS 27 or later can unpack this macOS.") }
        self.method = method
        (self.file, self.size, sha1, self.pieceSize, self.pieces) = (file, Int64(size), Data(head[40..<60]), pieceSize, pieces)
    }

    private func contents(of piece: Piece) throws -> Data {
        let data = try file.read(at: piece.place, count: piece.stored)
        return piece.stored == piece.size ? data : try data.decoded(method, size: piece.size)
    }

    /// Some bytes of Apple's disk image, without the rest of it.
    func read(at place: Int64, count: Int) throws -> Data {
        guard place >= 0, count >= 0, place <= size - Int64(count) else { throw ZipArchive.damaged }
        var result = Data(capacity: count), at = Int(place)
        while result.count < count {
            let inside = at % pieceSize, piece = try contents(of: pieces[at / pieceSize]).dropFirst(inside).prefix(count - result.count)
            result += piece
            at += piece.count
        }
        return result
    }

    /// Unpacks Apple's disk image and writes the disk that is in it. The image itself is never on the drive.
    func writeRawDisk(to url: URL, digest: Data) async throws {
        let map = try DiskImageMap(size: size, read: read), disk = try PlacedFile(creating: url)
        try disk.setSize(map.size)
        var sha384 = SHA384(), sha1 = Insecure.SHA1(), start: Int64 = 0
        let width = ProcessInfo.processInfo.activeProcessorCount * 2
        for first in stride(from: 0, to: pieces.count, by: width) {
            try Task.checkCancellation()
            let batch = pieces[first..<min(first + width, pieces.count)]
            let contents = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for (index, piece) in batch.enumerated() { group.addTask { (index, try contents(of: piece)) } }
                var all = [Data](repeating: Data(), count: batch.count)
                for try await (index, data) in group { all[index] = data }
                return all
            }
            for data in contents {
                sha384.update(data: data)
                sha1.update(data: data)
                let here = start..<start + Int64(data.count)
                for part in map.parts where part.source.overlaps(here) {
                    let common = part.source.clamped(to: here)
                    try disk.write(data[Int(common.lowerBound - start)..<Int(common.upperBound - start)], at: part.target + common.lowerBound - part.source.lowerBound)
                }
                start = here.upperBound
            }
        }
        guard Data(sha384.finalize()) == digest, Data(sha1.finalize()) == self.sha1 else { throw InstallerPackage.Failure(errorDescription: "Recovery in Apple’s installation package is damaged: its checksum isn’t the one that Apple gives.") }
        try map.check(disk)
        try disk.finish()
    }
}

/// Says where the sectors of a disk lie in Apple's disk image (UDIF) that isn't compressed. Its numbers are big-endian.
///
/// hdiutil could convert such an image as well. But it fills the sectors that are marked as unused with whatever it finds, so the result would not be the same every time. Here they are zeros.
nonisolated struct DiskImageMap: Sendable {
    /// Bytes in the image, and where they belong on the disk.
    struct Part: Sendable {
        let source: Range<Int64>
        let target: Int64
    }

    struct Table: Sendable {
        let name: String
        let crc: UInt32
        /// On the disk, in bytes: all that the checksum is about, one behind the other.
        let summed: [Range<Int64>]
    }

    private static let failure = InstallerPackage.Failure(errorDescription: "The disk image of Recovery isn’t as expected.")
    private static let sector: Int64 = 512

    let size: Int64
    let parts: [Part]
    let tables: [Table]

    init(size imageSize: Int64, read: (Int64, Int) throws -> Data) throws {
        guard imageSize >= 512 else { throw Self.failure }
        let end = try read(imageSize - 512, 512)
        guard end.prefix(4) == Data("koly".utf8), let data = end.checked(UInt64.self, at: 24, bigEndian: true), let list = end.checked(UInt64.self, at: 216, bigEndian: true), let length = end.checked(UInt64.self, at: 224, bigEndian: true),
              let sectors = end.checked(UInt64.self, at: 492, bigEndian: true), length <= 64 << 20, Int64(list + length) <= imageSize,
              // Recovery has 1.6 GB. A number that is far off must not keep us busy for days
              (1...32 << 20).contains(sectors),
              let entries = (AttachedImage.plist(try read(Int64(list), length))?["resource-fork"] as? [String: Any])?["blkx"] as? [[String: Any]] else { throw Self.failure }
        var parts: [Part] = [], tables: [Table] = [], covered = 0
        for entry in entries {
            guard let table = entry["Data"] as? Data, table.prefix(4) == Data("mish".utf8), table.checked(UInt64.self, at: 8, bigEndian: true) == covered, let count = table.checked(UInt64.self, at: 16, bigEndian: true),
                  let start = table.checked(UInt64.self, at: 24, bigEndian: true), table.checked(UInt32.self, at: 64, bigEndian: true) == 2, let crc = table.checked(UInt32.self, at: 72, bigEndian: true),
                  let rows = table.checked(UInt32.self, at: 200, bigEndian: true), rows <= (table.count - 204) / 40, covered + count <= sectors else { throw Self.failure }
            var inside = 0, summed: [Range<Int64>] = []
            for row in 0..<rows {
                let at = 204 + 40 * row
                guard let kind = table.checked(UInt32.self, at: at, bigEndian: true) else { throw Self.failure }
                if kind == 0x7FFF_FFFE || kind == 0xFFFF_FFFF { continue }   // a comment, the end
                guard (0...2).contains(kind), table.checked(UInt64.self, at: at + 8, bigEndian: true) == inside, let length = table.checked(UInt64.self, at: at + 16, bigEndian: true), inside + length <= count else { throw Self.failure }
                let target = Int64(covered + inside) * Self.sector, bytes = Int64(length) * Self.sector
                if kind == 1 {
                    guard let offset = table.checked(UInt64.self, at: at + 24, bigEndian: true), let stored = table.checked(UInt64.self, at: at + 32, bigEndian: true), Int64(stored) == bytes,
                          Int64(data + start + offset) + bytes <= imageSize else { throw Self.failure }
                    parts.append(Part(source: Int64(data + start + offset)..<Int64(data + start + offset) + bytes, target: target))
                }
                if kind != 2 { summed.append(target..<target + bytes) }   // unused sectors are not in the checksum
                inside += length
            }
            guard inside == count else { throw Self.failure }
            tables.append(Table(name: entry["Name"] as? String ?? "", crc: UInt32(crc), summed: summed))
            covered += count
        }
        guard covered == sectors else { throw Self.failure }
        (size, self.parts, self.tables) = (Int64(sectors) * Self.sector, parts, tables)
    }

    /// Reads the finished disk back and compares it with Apple's checksums.
    func check(_ disk: PlacedFile) throws {
        for table in tables {
            var crc: UInt32 = 0
            for range in table.summed {
                for place in stride(from: range.lowerBound, to: range.upperBound, by: 4 << 20) {
                    try Task.checkCancellation()
                    crc = try disk.read(at: place, count: Int(min(4 << 20, range.upperBound - place))).crc32(after: crc)
                }
            }
            guard crc == table.crc else { throw InstallerPackage.Failure(errorDescription: "Recovery’s disk wasn’t written as Apple made it. Maybe this Mac’s drive is full or damaged.") }
        }
    }
}

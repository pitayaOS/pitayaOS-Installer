import Foundation
import zlib

/// The partition RecoveryImage. Our loader copies the raw disk in it into memory, and Recovery runs from there.
/// First comes 1 MiB with the size and the checksum of each piece, then the disk. All numbers are little-endian. The loader's side is recovery.c of planckBoot.
nonisolated struct RecoveryPartition: Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let name = "RecoveryImage"
    /// Our own. Its bytes on the drive read “ERIPOCEVRYIMAGE1”: by this the loader finds it.
    static let type = UUID(uuid: (0x50, 0x49, 0x52, 0x45, 0x43, 0x4F, 0x56, 0x45, 0x52, 0x59, 0x49, 0x4D, 0x41, 0x47, 0x45, 0x31))
    static let size: Int64 = 2 << 30

    private static let mark = Data("PIRECOV1".utf8)
    private static let piece = 1 << 20
    /// So many checksums fit, and no more does the loader take.
    private static let mostPieces: Int64 = 2047

    /// Writes the raw disk and its checksums into the partition that begins at `at` in the file or drive, and never beyond it.
    @concurrent static func write(disk url: URL, to handle: FileHandle, at start: Int64, size: Int64) async throws {
        let disk = try PlacedFile(reading: url), target = PlacedFile(handle), bytes = try disk.size()
        guard start >= 0, start % 4096 == 0 else { throw Failure(errorDescription: "The partition for Recovery begins at a wrong place.") }
        try check(bytes: bytes, in: size)
        // Without its beginning the partition counts as empty. So it comes last: if the writing is interrupted, the loader doesn't take a half disk
        try target.write(Data(count: piece), at: start)
        var head = mark
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { head.append(contentsOf: $0) } }
        append(UInt64(bytes)); append(UInt32(piece)); append(UInt32((bytes + Int64(piece) - 1) / Int64(piece)))
        for place in stride(from: 0, to: bytes, by: piece) {
            try Task.checkCancellation()
            let data = try disk.read(at: place, count: Int(min(Int64(piece), bytes - place)))
            append(data.crc32())
            // The loader reads whole blocks of 4096 bytes
            try target.write(data + Data(count: (4096 - data.count % 4096) % 4096), at: start + Int64(piece) + place)
        }
        try target.finish()
        try target.write(head + Data(count: piece - head.count), at: start)
        try target.finish()
        withExtendedLifetime(handle) {}
    }

    /// Reads the partition as the loader does, and compares each piece with its checksum. With `disk`, what lies there has to be that disk as well. Gives back the size of the disk.
    @discardableResult @concurrent static func check(_ handle: FileHandle, at start: Int64, size: Int64, disk url: URL? = nil) async throws -> Int64 {
        let file = PlacedFile(handle), disk = try url.map { try PlacedFile(reading: $0) }
        guard size >= Int64(piece) else { throw Failure(errorDescription: "The partition for Recovery is too small.") }
        let head = try file.read(at: start, count: piece)
        guard head.prefix(8) == mark, let bytes = head.checked(UInt64.self, at: 8).map(Int64.init), head.checked(UInt32.self, at: 16) == piece else { throw Failure(errorDescription: "The partition for Recovery is empty, or it isn’t complete.") }
        try check(bytes: bytes, in: size)
        let pieces = Int((bytes + Int64(piece) - 1) / Int64(piece))
        guard head.checked(UInt32.self, at: 20) == pieces, head.dropFirst(24 + 4 * pieces).allSatisfy({ $0 == 0 }), try disk == nil || disk?.size() == bytes else { throw Failure(errorDescription: "The beginning of the partition for Recovery is wrong.") }
        for index in 0..<pieces {
            try Task.checkCancellation()
            let place = Int64(index * piece), count = Int(min(Int64(piece), bytes - place)), data = try file.read(at: start + Int64(piece) + place, count: count)
            guard data.crc32() == head.read(UInt32.self, at: 24 + 4 * index).littleEndian, try disk == nil || disk?.read(at: place, count: count) == data else { throw Failure(errorDescription: "Recovery wasn’t written correctly: piece \(index + 1) of \(pieces) is wrong.") }
        }
        withExtendedLifetime(handle) {}
        return bytes
    }

    /// The same in a file, as planckBoot's recovery-part.py makes it: it ends with a whole piece.
    static func file(of disk: Data) -> Data {
        let pieces = stride(from: disk.startIndex, to: disk.endIndex, by: piece).map { disk[$0..<min($0 + piece, disk.endIndex)] }
        var head = mark
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { head.append(contentsOf: $0) } }
        append(UInt64(disk.count)); append(UInt32(piece)); append(UInt32(pieces.count))
        for data in pieces { append(Data(data).crc32()) }
        return head + Data(count: piece - head.count) + disk + Data(count: (piece - disk.count % piece) % piece)
    }

    private static func check(bytes: Int64, in size: Int64) throws {
        guard bytes > 0, bytes % 512 == 0 else { throw Failure(errorDescription: "Recovery’s disk is incomplete.") }
        guard (bytes + 4095) / 4096 * 4096 <= size - Int64(piece), bytes <= mostPieces * Int64(piece) else { throw Failure(errorDescription: "Recovery’s disk is too large for its partition.") }
    }
}

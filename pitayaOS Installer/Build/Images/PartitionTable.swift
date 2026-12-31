import Foundation
import zlib

/// A GUID partition table for a drive of exactly one size, as in the UEFI specification, chapter 5.
nonisolated struct PartitionTable: Sendable {
    struct Partition: Hashable, Sendable {
        let name: String
        fileprivate(set) var type: UUID
        var id = UUID()
        /// In bytes.
        let start: Int64
        let size: Int64

        var end: Int64 { start + size }
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    let size: Int64
    let sector: Int
    let id: UUID
    private(set) var partitions: [Partition]

    /// Both tables have room for 128 partitions.
    static let entryBytes = 128 * 128

    init(size: Int64, sector: Int, id: UUID = UUID(), partitions: [Partition]) throws {
        guard [512, 4096].contains(sector), size % Int64(sector) == 0, size >= 4 << 20 else { throw Failure(errorDescription: "A drive of \(size) bytes in sectors of \(sector) can’t be laid out.") }
        (self.size, self.sector, self.id, self.partitions) = (size, sector, id, partitions)
        guard partitions.count <= 128, Set(partitions.map(\.id)).count == partitions.count else { throw Failure(errorDescription: "Two partitions have the same number.") }
        var free = Int64(2 * sector + Self.entryBytes)
        for partition in partitions {
            guard partition.start >= free, partition.size > 0, partition.start % Int64(sector) == 0, partition.size % Int64(sector) == 0, partition.end <= size - Int64(Self.entryBytes + sector),
                  partition.name.utf16.count <= 35 else { throw Failure(errorDescription: "The partition “\(partition.name)” doesn’t fit.") }
            free = partition.end
        }
    }

    /// The same table with other types. All identifiers stay, so it is still the same drive.
    func changingTypes(_ type: (Partition) -> UUID) -> PartitionTable {
        var table = self
        for index in partitions.indices { table.partitions[index].type = type(partitions[index]) }
        return table
    }

    /// The first sectors of the drive: a protective MBR, the header and the entries.
    var beginning: Data {
        var mbr = Data(count: sector)
        mbr.write(UInt8(0), at: 446)
        for (offset, byte) in [0x00, 0x02, 0x00, 0xEE, 0xFF, 0xFF, 0xFF].enumerated() { mbr.write(UInt8(byte), at: 447 + offset) }
        mbr.write(UInt32(1).littleEndian, at: 454)
        mbr.write(UInt32(clamping: sectors - 1).littleEndian, at: 458)
        mbr.write(UInt16(0xAA55).littleEndian, at: 510)
        return mbr + header(at: 1, other: sectors - 1, entries: 2) + entries
    }

    /// The last sectors, with a second copy of the entries and the header.
    var ending: Data { entries + header(at: sectors - 1, other: 1, entries: sectors - 1 - entrySectors) }
    var endingStart: Int64 { size - Int64(ending.count) }

    private var sectors: Int64 { size / Int64(sector) }
    private var entrySectors: Int64 { Int64(Self.entryBytes / sector) }

    private var entries: Data {
        var data = Data(count: Self.entryBytes)
        for (index, partition) in partitions.enumerated() {
            let at = index * 128
            data.replaceSubrange(at..<at + 16, with: partition.type.littleEndianBytes)
            data.replaceSubrange(at + 16..<at + 32, with: partition.id.littleEndianBytes)
            data.write((partition.start / Int64(sector)).littleEndian, at: at + 32)
            data.write((partition.end / Int64(sector) - 1).littleEndian, at: at + 40)
            for (place, unit) in partition.name.utf16.enumerated() { data.write(unit.littleEndian, at: at + 56 + 2 * place) }
        }
        return data
    }

    private func header(at here: Int64, other: Int64, entries first: Int64) -> Data {
        var data = Data(count: sector)
        data.replaceSubrange(0..<8, with: Data("EFI PART".utf8))
        data.write(UInt32(0x10000).littleEndian, at: 8)
        data.write(UInt32(92).littleEndian, at: 12)
        data.write(here.littleEndian, at: 24)
        data.write(other.littleEndian, at: 32)
        // Where partitions may lie: only where some do. Nothing is to be put into the gaps
        data.write((partitions.first.map { $0.start / Int64(sector) } ?? 2 + entrySectors).littleEndian, at: 40)
        data.write((partitions.last.map { $0.end / Int64(sector) - 1 } ?? sectors - 2 - entrySectors).littleEndian, at: 48)
        data.replaceSubrange(56..<72, with: id.littleEndianBytes)
        data.write(first.littleEndian, at: 72)
        data.write(UInt32(128).littleEndian, at: 80)
        data.write(UInt32(128).littleEndian, at: 84)
        data.write(CRC32.of(entries).littleEndian, at: 88)
        data.write(CRC32.of(data.prefix(92)).littleEndian, at: 16)
        return data
    }
}

/// The usual one, as in zlib, partition tables and Ethernet.
nonisolated enum CRC32 {
    static func of(_ data: Data) -> UInt32 { data.withUnsafeBytes { of($0) } }
    static func of(_ bytes: UnsafeRawBufferPointer) -> UInt32 { UInt32(truncatingIfNeeded: crc32_z(0, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count)) }
}

nonisolated extension UUID {
    /// As a partition table has it: the first three numbers with their lowest byte first.
    var littleEndianBytes: Data {
        let b = uuid
        return Data([b.3, b.2, b.1, b.0, b.5, b.4, b.7, b.6, b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15])
    }
}

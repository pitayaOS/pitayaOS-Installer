import Foundation

/// The partition that stands in for the flash chip with the settings (PitayaNOR), as it is on a new drive: blank, and marked as laid out to the end and nobody's yet.
/// After partition.md of the project PitayaNOR, layout version 1.
/// It names no board, so an image can be made for one that nobody knows yet: the driver enters the board before its first change. The loader only reads.
///
/// This is only for a new image. On a drive with an old store there is an order to keep, and a question to ask: see that page.
nonisolated enum SettingsStore {
    static let size = 16 << 20
    static let name = "PitayaNOR", type = UUID(uuidString: "DDD47AC9-C75D-45FE-A2A2-D4783A985CAE")!
    /// Where the two copies of the mark lie, and the chip's contents end.
    static let marks = [0xFFE000, 0xFFF000]
    private static let markSize = 0x1000

    /// Every byte ff, as in an erased chip: zeros would be taken for contents.
    private static func blank(_ range: Range<Int>) -> Data { Data(repeating: 0xFF, count: range.count) }

    /// Lays it out: `write` gets the data and its place in the partition, `finish` has to bring all that was written to the drive, and `read` to give back what lies there.
    /// Old marks go first and the new ones come last, after the rest was compared. So wherever it is interrupted, no mark stands over contents that it doesn't belong to.
    /// Whatever was in the partition is lost: whether that may be, has to be asked before.
    static func layOut(id: UUID = UUID(), write: (Data, Int) throws -> Void, finish: () throws -> Void, read: (Range<Int>) throws -> Data) throws {
        func compare(_ data: Data, _ place: Int) throws {
            guard try read(place..<place + data.count) == data else { throw PartitionTable.Failure(errorDescription: "The partition for the settings couldn’t be written.") }
        }
        let contents = 0..<marks[0], end = marks[0]..<size
        for part in [end, contents] {
            try write(blank(part), part.lowerBound)
            try finish()
        }
        for part in [contents, end] { try compare(blank(part), part.lowerBound) }
        let copies = marks.enumerated().map { (place: $1, data: mark(id: id, serial: UInt64($0 + 1))) }
        for copy in copies { try write(copy.data, copy.place) }
        try finish()
        for copy in copies { try compare(copy.data, copy.place) }
    }

    /// Whether it is as it was laid out: blank, with both copies of one mark that names nobody.
    static func isNew(_ data: Data) -> Bool {
        let data = Data(data)
        guard data.count == size, data.prefix(marks[0]).allSatisfy({ $0 == 0xFF }) else { return false }
        let b = Array(data[marks[0] + 24..<marks[0] + 40])
        let id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        return marks.enumerated().allSatisfy { data[$1..<$1 + markSize] == mark(id: id, serial: UInt64($0 + 1)) }
    }

    static func mark(id: UUID, serial: UInt64) -> Data {
        var data = Data(count: markSize)
        data.replaceSubrange(0..<8, with: Data("PNORMARK".utf8))
        data.write(UInt32(1).littleEndian, at: 8)
        data.write(serial.littleEndian, at: 16)
        data.replaceSubrange(24..<40, with: withUnsafeBytes(of: id.uuid) { Data($0) })
        // 40 to 56, the owner, stays zero. The driver enters the board
        data.write(CRC32.of(data.prefix(markSize - 4)).littleEndian, at: markSize - 4)
        return data
    }
}

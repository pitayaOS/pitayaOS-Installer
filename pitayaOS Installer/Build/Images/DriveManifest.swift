import CryptoKit
import Foundation

/// What of an image has to be written to the drive, with a checksum for each stretch. Everything else on the drive may stay as it is.
///
/// Whoever writes: first zeros over the first MiB, then all other stretches, then read them back and compare, and the stretch at 0 last. It has the partition table, so a drive that wasn't finished doesn't start.
nonisolated struct DriveManifest: Hashable, Sendable {
    struct Stretch: Hashable, Sendable {
        /// Only zeros. They have to be written, too.
        let isZero: Bool
        /// In bytes. The offset is always a multiple of 1 MiB; only the last stretch may be shorter than that.
        let offset, count: Int64
        /// SHA-256, 32 bytes.
        let checksum: Data

        var end: Int64 { offset + count }
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Of the whole drive.
    let size: Int64
    let sector: Int
    let stretches: [Stretch]

    /// The most that lies in one stretch of data, so that a damaged one is soon written again.
    static let most: Int64 = 256 << 20

    init(size: Int64, sector: Int, stretches: [Stretch]) { (self.size, self.sector, self.stretches) = (size, sector, stretches) }

    /// Looks at the finished image. Whatever is written to it afterwards makes this list wrong.
    /// - Parameter complete: these ranges are taken as a whole. From all others only what holds data.
    init(_ file: DriveFile, sector: Int, complete: [Range<Int64>], progress: (Double) -> Void = { _ in }) throws {
        let step = DriveLayout.mebibyte, size = file.size, data = try file.dataRanges()
        // Both as numbers of whole MiB
        func units(_ range: Range<Int64>) -> Range<Int64> { range.lowerBound / step..<(range.upperBound + step - 1) / step }
        let always = IndexSet(complete.map(units)), all = always.union(IndexSet(data.map(units)))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(step), alignment: 1 << 14); defer { buffer.deallocate() }
        var stretches: [Stretch] = [], current: (isZero: Bool, offset: Int64, count: Int64)?, hash = SHA256(), done = 0
        func close() {
            if let current { stretches.append(.init(isZero: current.isZero, offset: current.offset, count: current.count, checksum: Data(hash.finalize()))) }
            (current, hash) = (nil, SHA256())
        }
        for unit in all {
            if done % 16 == 0 { try Task.checkCancellation(); progress(Double(done) / Double(all.count)) }
            done += 1
            let offset = Int64(unit) * step, count = min(step, size - offset), part = UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(count)])
            try file.read(into: part, at: offset)
            let isZero = part.isZero
            if isZero, !always.contains(unit) { continue }
            // The first MiB stays alone: it is written last
            if let last = current, last.isZero != isZero || last.offset + last.count != offset || last.offset == 0 || !isZero && last.count >= Self.most { close() }
            current = (isZero, current?.offset ?? offset, (current?.count ?? 0) + count)
            hash.update(bufferPointer: UnsafeRawBufferPointer(part))
        }
        close()
        self.init(size: size, sector: sector, stretches: stretches)
        progress(1)
    }

    // MARK: As text, to lie beside an image

    var text: String {
        (["size \(size)", "sector \(sector)"] + stretches.map { "\($0.isZero ? "zero" : "data") \($0.offset) \($0.count) \($0.checksum.map { String(format: "%02x", $0) }.joined())" }).joined(separator: "\n") + "\n"
    }

    init(text: String) throws {
        let damaged = Failure(errorDescription: "The list that belongs to the disk image is damaged.")
        let lines = text.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        guard lines.count > 2, lines[0].count == 2, lines[0][0] == "size", let size = Int64(lines[0][1]), size > 0, lines[1].count == 2, lines[1][0] == "sector", let sector = Int(lines[1][1]), [512, 4096].contains(sector) else { throw damaged }
        var end: Int64 = 0
        let stretches = try lines.dropFirst(2).map { words in
            guard words.count == 4, ["data", "zero"].contains(words[0]), let offset = Int64(words[1]), let count = Int64(words[2]), offset >= end, offset % DriveLayout.mebibyte == 0, count > 0, count <= size, offset <= size - count,
                  words[3].utf8.count == 64 else { throw damaged }
            let digits = Array(words[3].utf8), checksum = try stride(from: 0, to: 64, by: 2).map { at in
                guard let high = Character(UnicodeScalar(digits[at])).hexDigitValue, let low = Character(UnicodeScalar(digits[at + 1])).hexDigitValue else { throw damaged }
                return UInt8(high << 4 | low)
            }
            end = offset + count
            return Stretch(isZero: words[0] == "zero", offset: offset, count: count, checksum: Data(checksum))
        }
        guard stretches.first?.offset == 0 else { throw damaged }
        self.init(size: size, sector: sector, stretches: stretches)
    }
}

/// SHA-256 of something that comes in pieces.
nonisolated struct Checksum {
    private var hash = SHA256()
    mutating func update(_ bytes: UnsafeRawBufferPointer) { hash.update(bufferPointer: bytes) }
    var value: Data { Data(hash.finalize()) }
}

private nonisolated extension IndexSet {
    init(_ ranges: [Range<Int64>]) {
        self.init()
        for range in ranges { insert(integersIn: Int(range.lowerBound)..<Int(range.upperBound)) }
    }
}

import Foundation

/// A FAT32 file system with some files and folders, made in one go: the partition that the board's firmware starts from. After Microsoft's "FAT32 File System Specification", 1.03.
nonisolated struct FATVolume: Sendable {
    struct File: Sendable {
        /// Such as overlays/nospi10.dtbo. The folders are made with it.
        let path: String
        let contents: Data
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    let label: String
    let size: Int64
    let sector: Int
    let files: [File]
    var serial = UInt32.random(in: 1 ... .max)
    var date = Date()

    private static let reserved = 32, copies = 2

    /// The volume's bytes, without the zeros at its end.
    func contents() throws -> Data {
        let sectors = Int(size) / sector
        guard [512, 4096].contains(sector), Int(size) % sector == 0, sectors <= UInt32.max else { throw Failure(errorDescription: "The size of the partition “\(label)” isn’t possible.") }
        guard label.utf8.count <= 11, label.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { throw Failure(errorDescription: "“\(label)” can’t be the name of a FAT32 volume.") }
        let root = Folder()
        for file in files { try root.add(file, on: label) }
        // FAT32 is only what has at least 65525 clusters. The largest clusters that leave so many
        func clusters(_ perCluster: Int) -> Int { (sectors - Self.reserved - Self.copies * tableSectors(sectors, perCluster)) / perCluster }
        guard let perCluster = [64, 32, 16, 8, 4, 2, 1].first(where: { $0 * sector <= 32768 && clusters($0) >= 65525 }) else {
            throw Failure(errorDescription: "The partition “\(label)” is too small for FAT32.")
        }
        let count = clusters(perCluster), clusterBytes = perCluster * sector, table = tableSectors(sectors, perCluster)
        let dataStart = (Self.reserved + Self.copies * table) * sector

        // Which clusters each folder and file has: one after the other, beginning with the root folder
        var chain: [UInt32] = [0x0FFF_FFF8, 0x0FFF_FFFF], body: [(cluster: Int, data: Data)] = []
        func addChain(_ bytes: Int) throws -> Int {
            let first = chain.count, length = (bytes + clusterBytes - 1) / clusterBytes
            guard first - 2 + length <= count else { throw Failure(errorDescription: "The files don’t fit on “\(label)”.") }
            for index in 0..<length { chain.append(index == length - 1 ? 0x0FFF_FFFF : UInt32(first + index + 1)) }
            return length == 0 ? 0 : first
        }
        /// Gives back the folder's first cluster. The first entries are the volume's name in the root folder, and in all others the folder itself and the one it is in.
        func place(_ folder: Folder, in parent: Int?) throws -> Int {
            let names = Self.names(folder.items.map(\.name)), entries = (parent == nil ? 1 : 2) + zip(folder.items, names).map { 1 + ($1.isWhole ? 0 : Self.longEntries($0.name)) }.reduce(0, +)
            let own = try addChain(entries * 32)
            var data = parent.map { parent in
                entry(shortName: Self.padded("."), attributes: 0x10, cluster: own, size: 0) + entry(shortName: Self.padded(".."), attributes: 0x10, cluster: parent == 2 ? 0 : parent, size: 0)
            } ?? entry(shortName: Array(label.padding(toLength: 11, withPad: " ", startingAt: 0).utf8), attributes: 0x08, cluster: 0, size: 0)
            for (item, name) in zip(folder.items, names) {
                if !name.isWhole { data += longName(item.name, for: name.short) }
                switch item.kind {
                case .folder(let folder): data += entry(shortName: name.short, lowercase: name.lowercase, attributes: 0x10, cluster: try place(folder, in: own), size: 0)
                case .file(let contents):
                    let first = try addChain(contents.count)
                    data += entry(shortName: name.short, lowercase: name.lowercase, attributes: 0x20, cluster: first, size: UInt32(contents.count))
                    if first > 0 { body.append((first, contents)) }
                }
            }
            body.append((own, data))
            return own
        }
        _ = try place(root, in: nil)

        var volume = Data(count: dataStart + (chain.count - 2) * clusterBytes)
        let boot = bootSector(sectors: sectors, perCluster: perCluster, table: table)
        var info = Data(count: sector)
        info.write(UInt32(0x4161_5252).littleEndian, at: 0)
        info.write(UInt32(0x6141_7272).littleEndian, at: 484)
        info.write(UInt32(count - (chain.count - 2)).littleEndian, at: 488)
        info.write(UInt32(chain.count).littleEndian, at: 492)
        info.write(UInt32(0xAA55_0000).littleEndian, at: 508)
        // Both a second time from sector 6 on
        for at in [0, 6] {
            volume.replaceSubrange(at * sector..<(at + 1) * sector, with: boot)
            volume.replaceSubrange((at + 1) * sector..<(at + 2) * sector, with: info)
        }
        let links = chain.reduce(into: Data(capacity: chain.count * 4)) { data, link in Swift.withUnsafeBytes(of: link.littleEndian) { data.append(contentsOf: $0) } }
        for copy in 0..<Self.copies {
            let at = (Self.reserved + copy * table) * sector
            volume.replaceSubrange(at..<at + links.count, with: links)
        }
        for (cluster, data) in body {
            let at = dataStart + (cluster - 2) * clusterBytes
            volume.replaceSubrange(at..<at + data.count, with: data)
        }
        return volume
    }

    /// What is in a folder, in the order in which it came.
    private final class Folder {
        enum Kind { case file(Data), folder(Folder) }
        private(set) var items: [(name: String, kind: Kind)] = []

        func add(_ file: File, on label: String) throws {
            var folder = self
            let names = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            for name in names {
                guard !name.isEmpty, name.utf16.count <= 255, !name.hasSuffix("."), !name.hasSuffix(" "), !name.unicodeScalars.contains(where: { $0.value < 32 || "\\:*?\"<>|".unicodeScalars.contains($0) }) else {
                    throw Failure(errorDescription: "“\(file.path)” can’t be on “\(label)”.")
                }
            }
            func item(_ name: String) -> Kind? { folder.items.first { $0.name.lowercased() == name.lowercased() }?.kind }
            let same = Failure(errorDescription: "“\(file.path)” would be on “\(label)” twice.")
            for name in names.dropLast() {
                switch item(name) {
                case .folder(let next): folder = next
                case .file: throw same
                case nil:
                    let next = Folder()
                    folder.items.append((name, .folder(next)))
                    folder = next
                }
            }
            guard let name = names.last, item(name) == nil else { throw same }
            guard file.contents.count <= UInt32.max else { throw Failure(errorDescription: "“\(file.path)” is too large for “\(label)”.") }
            folder.items.append((name, .file(file.contents)))
        }
    }

    /// The name of eleven letters that every entry has. The board's firmware and our loader look for that one, so a name that fits must be there as it is.
    struct ShortName: Equatable {
        let short: [UInt8]
        /// Says that the name, 0x08, or its extension, 0x10, is to be shown in small letters.
        var lowercase: UInt8 = 0
        /// Whether the short name says it all. If not, entries with the whole name stand before it.
        var isWhole = true

        /// nil if the name doesn't fit.
        init?(_ name: String) {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false).map { Array($0.utf8) }
            guard (1...2).contains(parts.count), (1...8).contains(parts[0].count), parts.count == 1 || (1...3).contains(parts[1].count), parts.joined().allSatisfy(Self.isPossible) else { return nil }
            short = padded(name)
            for (part, mark) in zip(parts, [UInt8(0x08), 0x10]) where part.contains(where: Self.isSmall) {
                if part.contains(where: { (65...90).contains($0) }) { isWhole = false } else { lowercase |= mark }
            }
            if !isWhole { lowercase = 0 }
        }

        /// A made-up one, such as BCM271~1DTB.
        init(_ name: String, number: Int) {
            let dot = name.lastIndex(of: "."), end = "~\(number)"
            func possible(_ text: Substring, _ count: Int) -> String { String(decoding: text.utf8.filter(Self.isPossible).prefix(count), as: UTF8.self) }
            short = padded(possible(name[..<(dot ?? name.endIndex)], 8 - end.utf8.count) + end + "." + possible(dot.map { name[$0...].dropFirst() } ?? "", 3))
            isWhole = false
        }

        private static func isSmall(_ letter: UInt8) -> Bool { (97...122).contains(letter) }
        private static func isPossible(_ letter: UInt8) -> Bool { isSmall(letter) || (65...90).contains(letter) || (48...57).contains(letter) || "$%'-_@~`!(){}^#&".utf8.contains(letter) }
    }

    /// The short names in one folder, each only once.
    static func names(_ names: [String]) -> [ShortName] {
        let fitting = names.map { ShortName($0) }
        var used = Set(fitting.compactMap { $0?.short })
        return zip(names, fitting).map { name, fits in
            if let fits { return fits }
            var number = 1, made = ShortName(name, number: number)
            while !used.insert(made.short).inserted { number += 1; made = ShortName(name, number: number) }
            return made
        }
    }

    /// Eight letters and three, both filled up with spaces, without the dot.
    private static func padded(_ name: String) -> [UInt8] {
        if name == "." || name == ".." { return Array(name.utf8) + Array(repeating: 0x20, count: 11 - name.utf8.count) }
        let dot = name.lastIndex(of: "."), parts = [(name[..<(dot ?? name.endIndex)], 8), (dot.map { name[$0...].dropFirst() } ?? "", 3)]
        return parts.flatMap { text, count in Array((Array(text.utf8) + Array(repeating: 0x20, count: count)).prefix(count)).map { (97...122).contains($0) ? $0 - 32 : $0 } }
    }

    /// Sectors for one table, a little more than needed.
    private func tableSectors(_ sectors: Int, _ perCluster: Int) -> Int { ((sectors / perCluster + 2) * 4 + sector - 1) / sector }

    private func bootSector(sectors: Int, perCluster: Int, table: Int) -> Data {
        var data = Data(count: sector)
        data.replaceSubrange(0..<11, with: [0xEB, 0x58, 0x90] + Array("MSDOS5.0".utf8))
        data.write(UInt16(sector).littleEndian, at: 11)
        data.write(UInt8(perCluster), at: 13)
        data.write(UInt16(Self.reserved).littleEndian, at: 14)
        data.write(UInt8(Self.copies), at: 16)
        data.write(UInt8(0xF8), at: 21)
        data.write(UInt16(63).littleEndian, at: 24)
        data.write(UInt16(255).littleEndian, at: 26)
        data.write(UInt32(sectors).littleEndian, at: 32)
        data.write(UInt32(table).littleEndian, at: 36)
        data.write(UInt32(2).littleEndian, at: 44)       // the root folder's cluster
        data.write(UInt16(1).littleEndian, at: 48)       // the sector with the free space
        data.write(UInt16(6).littleEndian, at: 50)       // the second boot sector
        data.write(UInt8(0x80), at: 64)
        data.write(UInt8(0x29), at: 66)
        data.write(serial.littleEndian, at: 67)
        data.replaceSubrange(71..<90, with: Array(label.padding(toLength: 11, withPad: " ", startingAt: 0).utf8) + Array("FAT32   ".utf8))
        data.write(UInt16(0xAA55).littleEndian, at: 510)
        return data
    }

    private func entry(shortName: [UInt8], lowercase: UInt8 = 0, attributes: UInt8, cluster: Int, size: UInt32) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let day = UInt16((max(now.year!, 1980) - 1980) << 9 | now.month! << 5 | now.day!), time = UInt16(now.hour! << 11 | now.minute! << 5 | now.second! / 2)
        var data = Data(count: 32)
        data.replaceSubrange(0..<11, with: shortName)
        data.write(attributes, at: 11)
        data.write(lowercase, at: 12)
        for at in [14, 22] { data.write(time.littleEndian, at: at) }
        for at in [16, 18, 24] { data.write(day.littleEndian, at: at) }
        data.write(UInt16(cluster >> 16).littleEndian, at: 20)
        data.write(UInt16(cluster & 0xFFFF).littleEndian, at: 26)
        data.write(size.littleEndian, at: 28)
        return data
    }

    private static func longEntries(_ name: String) -> Int { (name.utf16.count + 12) / 13 }

    /// The entries with the whole name, its end first. A checksum ties them to the short name.
    private func longName(_ name: String, for short: [UInt8]) -> Data {
        let check = short.reduce(UInt8(0)) { ($0 >> 1 | $0 << 7) &+ $1 }, units = Array(name.utf16), count = Self.longEntries(name)
        return (1...count).reversed().reduce(into: Data()) { result, number in
            var data = Data(count: 32)
            data.write(UInt8(number == count ? number | 0x40 : number), at: 0)
            data.write(UInt8(0x0F), at: 11)
            data.write(check, at: 13)
            for (index, place) in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30].enumerated() {
                let at = (number - 1) * 13 + index
                data.write((at < units.count ? units[at] : at == units.count ? 0 : 0xFFFF).littleEndian, at: place)
            }
            result += data
        }
    }
}

import CryptoKit
import Foundation

/// Reads the APFS volume on Recovery's raw disk without macOS: its files, who they belong to, and whether Apple's seal is still right. And gives our files to root.
///
/// A user can write into the disk, but what is new then belongs to nobody (99:99), and only root could change that with macOS's own means. In the raw disk it is two numbers for each file.
/// macOS wouldn't tell a user either: it shows all files of such a disk as his own, and some folders not at all.
/// Names and places as in Apple's “Apple File System Reference”. All numbers are little-endian, all blocks have 4096 bytes. The image must not be attached meanwhile.
nonisolated struct APFSOwners: Sendable, Equatable {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// A file, folder or link as the disk has it.
    struct File: Sendable, Equatable {
        /// Its number. A file that was replaced by another has a new one.
        let id: UInt64
        /// Its kind and its rights, as `stat` gives them.
        let mode: UInt16
        let owner, group, flags: UInt32
        /// In bytes. 0 for a folder, and for a file whose contents macOS has compressed into an attribute.
        let size: UInt64
        /// When its contents were changed the last time. Not for a folder: that changes with everything new in it.
        let modified: UInt64
        /// Everything that hangs on it, such as rules of protection, compressed contents, and where a link leads.
        var attributes: [String: Data] = [:]

        var isFolder: Bool { mode & 0xF000 == 0x4000 }
        var link: String? { attributes["com.apple.fs.symlink"].map { String(decoding: $0.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self) } }
    }

    /// Files, folders and links together.
    private(set) var files = 0
    /// Those that belong to nobody.
    private(set) var nobodys = 0
    /// The blocks of the volume's list of files. Each has the checksum of those below it.
    private(set) var nodes = 0
    private(set) var wrongHashes = 0
    /// The first change breaks the seal, and nothing can mend it: a kernel then has to be told not to ask for it.
    private(set) var isSealBroken = false
    /// The transaction in which that happened, or 0.
    private(set) var brokenIn: UInt64 = 0
    /// What the seal gives as the checksum of the uppermost block.
    private(set) var rootHash = Data()

    /// Exactly as Apple sealed it.
    var isUntouched: Bool { !isSealBroken && brokenIn == 0 && wrongHashes == 0 && nobodys == 0 }

    init(of disk: URL) throws { self = try Volume(PlacedFile(reading: disk)).look { _ in } }

    /// All that can be reached from the volume's root folder, by path. The paths begin without a slash.
    static func files(on disk: URL) throws -> [String: File] {
        var files: [UInt64: File] = [:], folders: [UInt64: [(name: String, id: UInt64)]] = [:], attributes: [UInt64: [String: Data]] = [:]
        _ = try Volume(PlacedFile(reading: disk)).look { record in
            switch record.kind {
            case 3: files[record.id] = try record.file()
            case 4:
                let (name, value) = try record.attribute()
                attributes[record.id, default: [:]][name] = value
            case 9: try folders[record.id, default: []].append(record.entry())
            default: break
            }
        }
        var result: [String: File] = [:], open: [(path: String, id: UInt64)] = [("", 2)], seen: Set<UInt64> = []   // 2: the root folder
        while let folder = open.popLast() {
            guard seen.insert(folder.id).inserted else { throw damaged }
            for entry in folders[folder.id] ?? [] {
                let path = folder.path.isEmpty ? entry.name : "\(folder.path)/\(entry.name)"
                guard var file = files[entry.id] else { throw damaged }
                file.attributes = attributes[entry.id] ?? [:]
                guard result.updateValue(file, forKey: path) == nil else { throw damaged }
                if file.isFolder { open.append((path, entry.id)) }
            }
        }
        return result
    }
    private init() {}

    /// Everything that belongs to nobody belongs to root:wheel afterwards. Nothing of Apple's belongs to nobody, so nothing of Apple's is changed. Gives back how many it were.
    @discardableResult static func giveToRoot(in disk: URL) throws -> Int {
        let file = try PlacedFile(updating: disk)
        var places: [Int64] = []
        _ = try Volume(file).look { if try $0.kind == 3 && $0.belongsToNobody { places.append($0.place + 72) } }
        // Only when all was read without a fault. The checksums in the blocks above stay as they are: the seal is broken anyway, and these blocks have none of their own
        for place in places { try file.write(Data(count: 8), at: place) }
        try file.finish()
        return places.count
    }

    /// Apple's checksum of a block, a kind of Fletcher's with 64 bits. It stands in the first 8 bytes and is about the rest.
    static func checksum(of block: Data) -> UInt64 {
        var a: UInt64 = 0, b: UInt64 = 0
        // 1022 numbers of 32 bits: neither sum can overflow before the end
        block.withUnsafeBytes { for at in stride(from: 8, to: $0.count - 3, by: 4) { a += UInt64($0.loadUnaligned(fromByteOffset: at, as: UInt32.self).littleEndian); b += a } }
        let all: UInt64 = 0xFFFF_FFFF, low = all - (a % all + b % all) % all
        return (all - (a % all + low) % all) << 32 | low
    }

    private static let damaged = Failure(errorDescription: "The file system of Recovery’s disk is damaged, or of a kind that this app doesn’t know.")

    // MARK: Blocks

    private struct Block {
        static let size = 4096
        let data: Data

        func number<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type, _ at: Int) throws -> Int {
            guard let value = data.checked(type, at: at) else { throw damaged }
            return value
        }
        func wide(_ at: Int) throws -> UInt64 {
            guard at >= 0, at + 8 <= data.count else { throw damaged }
            return data.read(UInt64.self, at: at).littleEndian
        }
    }

    /// A block of one of the sorted lists that APFS is made of.
    private struct Node {
        let block: Block
        let isRoot, isLeaf: Bool
        let level, count: Int
        private let hasFixedSizes: Bool
        private let rows, keys, values: Int

        init(_ block: Block) throws {
            let flags = try block.number(UInt16.self, 32)
            (isRoot, isLeaf, hasFixedSizes) = (flags & 1 != 0, flags & 2 != 0, flags & 4 != 0)
            (self.block, level, count) = try (block, block.number(UInt16.self, 34), block.number(UInt32.self, 36))
            rows = try 56 + block.number(UInt16.self, 40)
            keys = try rows + block.number(UInt16.self, 42)
            values = Block.size - (isRoot ? 40 : 0)
            guard isLeaf == (level == 0), rows + count * (hasFixedSizes ? 4 : 8) <= keys, keys <= values else { throw damaged }
        }

        /// Keys are counted from the end of the table, values backwards from the end of the block.
        func key(_ index: Int) throws -> Int { try keys + block.number(UInt16.self, rows + index * (hasFixedSizes ? 4 : 8)) }
        func value(_ index: Int, atLeast size: Int) throws -> Int {
            let at = try values - block.number(UInt16.self, rows + index * (hasFixedSizes ? 4 : 8) + (hasFixedSizes ? 2 : 4))
            guard at >= keys, at + size <= values else { throw damaged }
            return at
        }
        func valueSize(_ index: Int) throws -> Int { try block.number(UInt16.self, rows + index * 8 + 6) }
    }

    /// What the list of files says about one thing, in one of several records.
    private struct Record {
        let block: Block
        let id: UInt64
        /// 3 is a file, folder or link, 4 an attribute, 9 a name in a folder. More are not needed here.
        let kind: Int
        fileprivate let key, value, end: Int
        /// Where its value lies on the disk.
        let place: Int64

        var belongsToNobody: Bool { get throws { try block.number(UInt32.self, value + 72) == 99 && block.number(UInt32.self, value + 76) == 99 } }

        private func bytes(_ start: Int, _ count: Int) throws -> Data {
            guard start >= 0, count >= 0, start + count <= Block.size else { throw damaged }
            return Data(block.data[start..<start + count])
        }

        func file() throws -> File {
            let mode = try UInt16(block.number(UInt16.self, value + 80)), isFolder = mode & 0xF000 == 0x4000
            // Behind the fixed part come fields of different kinds: first a list of all, then their contents, each at a multiple of 8. Kind 8 begins with the size
            var size: UInt64 = 0
            if end - value > 96 {
                let count = try block.number(UInt16.self, value + 92)
                var contents = value + 96 + 4 * count
                for index in 0..<count {
                    let field = value + 96 + 4 * index, bytes = try block.number(UInt16.self, field + 2)
                    guard contents + bytes <= end else { throw damaged }
                    if try block.number(UInt8.self, field) == 8 { size = try block.wide(contents) }
                    contents += (bytes + 7) / 8 * 8
                }
            }
            return try File(id: id, mode: mode, owner: UInt32(block.number(UInt32.self, value + 72)), group: UInt32(block.number(UInt32.self, value + 76)), flags: UInt32(block.number(UInt32.self, value + 68)),
                            size: size, modified: isFolder ? 0 : block.wide(value + 24))
        }

        func attribute() throws -> (String, Data) {
            let name = try bytes(key + 10, block.number(UInt16.self, key + 8))
            return (String(decoding: name.prefix { $0 != 0 }, as: UTF8.self), try bytes(value, end - value))
        }

        /// The upper 22 bits of the length are a checksum of the name, by which macOS finds it whether its letters are large or small.
        func entry() throws -> (name: String, id: UInt64) {
            let name = try bytes(key + 12, block.number(UInt32.self, key + 8) & 0x3FF)
            guard end - value >= 18 else { throw damaged }
            return (String(decoding: name.prefix { $0 != 0 }, as: UTF8.self), try block.wide(value))
        }
    }

    // MARK: The volume

    /// The part of the disk that belongs to APFS, by the numbers of its blocks.
    private struct Container {
        let file: PlacedFile
        /// In bytes. That is no multiple of 4096 here.
        let start: Int64
        let blocks: Int

        func place(of block: Int) -> Int64 { start + Int64(block) * Int64(Block.size) }

        func block(_ number: Int) throws -> Block {
            guard (0..<blocks).contains(number) else { throw damaged }
            return Block(data: try file.read(at: place(of: number), count: Block.size))
        }

        func checkedBlock(_ number: Int) throws -> Block {
            let block = try block(number)
            guard try block.wide(0) == checksum(of: block.data) else { throw damaged }
            return block
        }

        /// The uppermost block of a map. A map says in which block a thing with a number lies.
        func root(ofMap number: Int) throws -> Int { try checkedBlock(number).number(UInt64.self, 48) }

        /// The block in which the thing with this number lies, as of a transaction.
        func find(_ id: UInt64, in root: Int, transaction: UInt64) throws -> Int {
            var node = try Node(checkedBlock(root))
            while true {
                // The last record that isn't behind the wanted one
                var low = 0, high = node.count
                while low < high {
                    let middle = (low + high) / 2, key = try node.key(middle), found = try node.block.wide(key)
                    if try found < id || found == id && node.block.wide(key + 8) <= transaction { low = middle + 1 } else { high = middle }
                }
                guard low > 0 else { throw damaged }
                if node.isLeaf {
                    guard try node.block.wide(node.key(low - 1)) == id else { throw damaged }
                    return try node.block.number(UInt64.self, node.value(low - 1, atLeast: 16) + 8)
                }
                let child = try Node(checkedBlock(node.block.number(UInt64.self, node.value(low - 1, atLeast: 8))))
                guard child.level == node.level - 1 else { throw damaged }
                node = child
            }
        }
    }

    private struct Volume {
        let container: Container
        let transaction: UInt64
        /// The volume's own block.
        let head: Block
        /// The uppermost block of its map.
        let map: Int

        init(_ file: PlacedFile) throws {
            // The table of partitions, in sectors of 512 bytes
            let table = Block(data: try file.read(at: 512, count: 512))
            guard table.data.prefix(8) == Data("EFI PART".utf8), case let (count, size) = try (table.number(UInt32.self, 80), table.number(UInt32.self, 84)), (1...128).contains(count), (128...512).contains(size) else { throw damaged }
            let list = Block(data: try file.read(at: Int64(table.number(UInt64.self, 72)) * 512, count: count * size)), used = (0..<count).filter { list.data[$0 * size..<$0 * size + 16].contains { $0 != 0 } }
            // A second one could be a boot container. Two of those in one machine, and Apple's installer stops with error 1019
            guard let only = used.first, used.count == 1, list.data[only * size..<only * size + 16] == DriveLayout.Kind.apfs.littleEndianBytes else { throw Failure(errorDescription: "Recovery’s disk has other partitions than expected.") }
            let start = try Int64(list.number(UInt64.self, only * size + 32)) * 512, end = try Int64(list.number(UInt64.self, only * size + 40) + 1) * 512

            let first = try Container(file: file, start: start, blocks: 1).block(0)
            container = Container(file: file, start: start, blocks: try first.number(UInt64.self, 40))
            guard first.data[32..<36] == Data("NXSB".utf8), try first.number(UInt32.self, 36) == Block.size, container.blocks <= 1 << 34, container.place(of: container.blocks) <= end, try end <= file.size() else { throw damaged }
            // The first block may be old. The newest that was written completely counts
            let saved = try first.number(UInt32.self, 104), place = try first.number(UInt64.self, 112)
            guard (1...4096).contains(saved) else { throw damaged }   // the highest bit would mean that they are scattered
            var newest: (transaction: UInt64, block: Block)?
            for number in place..<place + saved {
                let block = try container.block(number), transaction = try block.wide(16)
                if block.data[32..<36] == Data("NXSB".utf8), try block.wide(0) == checksum(of: block.data), transaction > newest?.transaction ?? 0 { newest = (transaction, block) }
            }
            guard let newest, try newest.block.wide(192) == 0 else { throw damaged }   // one volume and no second
            transaction = newest.transaction
            head = try container.checkedBlock(container.find(newest.block.wide(184), in: container.root(ofMap: newest.block.number(UInt64.self, 160)), transaction: transaction))
            guard head.data[32..<36] == Data("APSB".utf8), try head.wide(56) & 0x20 != 0 else { throw Failure(errorDescription: "This isn’t the disk of Apple’s Recovery.") }
            map = try container.root(ofMap: head.number(UInt64.self, 128))
        }

        private func place(of id: UInt64) throws -> Int { try container.find(id, in: map, transaction: transaction) }

        /// Goes through the whole list of files.
        func look(_ visit: (Record) throws -> Void) throws -> APFSOwners {
            var result = APFSOwners()
            let root = try head.wide(136), seal = try container.checkedBlock(place(of: head.wide(1024)))
            guard try seal.number(UInt32.self, 40) == 1, case let hash = try seal.number(UInt32.self, 44), hash + 32 <= Block.size, root <= 1 << 48 else { throw damaged }   // 1: SHA-256
            result.isSealBroken = try seal.number(UInt32.self, 36) & 1 != 0
            result.brokenIn = try seal.wide(48)
            result.rootHash = Data(seal.data[hash..<hash + 32])

            var open: [(id: UInt64, hash: Data, level: Int?)] = [(root, result.rootHash, nil)]
            while let next = open.popLast() {
                result.nodes += 1
                if result.nodes % 256 == 0 { try Task.checkCancellation() }
                guard result.nodes <= container.blocks else { throw damaged }
                let number = try place(of: next.id), block = try container.block(number), node = try Node(block)
                // A sealed volume's list has no heads in its blocks (0x10), but the checksums of the blocks below (0x08)
                guard try block.number(UInt16.self, 32) & 0x1C == 0x18, block.data.prefix(32).allSatisfy({ $0 == 0 }), next.level ?? node.level == node.level, node.isRoot == (next.level == nil) else { throw damaged }
                if Data(SHA256.hash(data: block.data)) != next.hash { result.wrongHashes += 1 }
                for index in 0..<node.count {
                    if !node.isLeaf {
                        // The number of the block below counts from the root's
                        let value = try node.value(index, atLeast: 40)
                        open.append((try root + UInt64(block.number(UInt64.self, value)), Data(block.data[value + 8..<value + 40]), node.level - 1))
                        continue
                    }
                    let key = try node.key(index), kind = try Int(block.wide(key) >> 60)
                    guard [3, 4, 9].contains(kind) else { continue }
                    let size = try node.valueSize(index), value = try node.value(index, atLeast: max(size, kind == 3 ? 92 : 4))
                    guard kind != 3 || size >= 92 else { throw damaged }
                    let record = try Record(block: block, id: block.wide(key) & ~0 >> 4, kind: kind, key: key, value: value, end: value + size, place: container.place(of: number) + Int64(value))
                    if kind == 3 {
                        result.files += 1
                        if try record.belongsToNobody { result.nobodys += 1 }
                    }
                    try visit(record)
                }
            }
            return result
        }
    }
}

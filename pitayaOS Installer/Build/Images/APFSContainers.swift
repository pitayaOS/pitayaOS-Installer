import CryptoKit
import Foundation

/// The drive's three APFS containers and what lies in them. Apple's own programs make them on the attached image; what those can't do is changed in the bytes while nothing is attached.
nonisolated struct APFSContainers: Sendable {
    enum Role {
        static let none: UInt16 = 0, recovery: UInt16 = 0x0004, preboot: UInt16 = 0x0010, xART: UInt16 = 0x0100, hardware: UInt16 = 0x0140
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    let url: URL
    let layout: DriveLayout
    let tools: DiskTools
    var restoreVersion: Data? = nil

    /// Apple's installer looks for the volumes of a Mac's boot container by their roles. diskutil has no letters for two of them.
    private static let bootVolumes: [(name: String, letter: String?, role: UInt16)] = [("iSCPreboot", "B", Role.preboot), ("xART", nil, Role.xART), ("Hardware", nil, Role.hardware), ("Recovery", "R", Role.recovery)]

    /// - Parameter progress: the shares of the package that are copied and compared, 0 to 2.
    func make(package: URL, progress: (Double) -> Void) async throws {
        // diskutil makes a container only on a partition of an ordinary type. All five stand in the table from the start, or it would let a container grow over the free space behind it
        try await Self.patiently {
            try write(layout.table.changingTypes { _ in DriveLayout.Kind.plain })
            // What a first try has left would confuse the second
            let file = try DriveFile(url, writable: true)
            for partition in [layout.bootContainer, layout.recovery] { try file.write(Data(count: Int(DriveLayout.mebibyte)), in: partition) }
            try file.finish()
            try await AttachedImage.opened(url, readOnly: false, tools: tools) { image in
                for partition in [layout.bootContainer, layout.recovery] {
                    try await tools.run(["/usr/sbin/diskutil", "apfs", "createContainer", image.partition(layout.number(of: partition))], or: "The APFS container “\(partition.name)” couldn’t be made.")
                }
            }
        }
        // APFS allows one volume for each 512 MiB. A Mac's boot container is as small as this one and has four
        guard try changeSuperblocks("NXSB", { $0.write(UInt32(Self.bootVolumes.count).littleEndian, at: 180); return true }) > 0 else { throw Failure(errorDescription: "The boot container wasn’t found in the image.") }

        let containers = [layout.bootContainer, layout.macOS, layout.recovery]
        try write(layout.table.changingTypes { containers.contains($0) ? DriveLayout.Kind.apfs : DriveLayout.Kind.plain })
        try await AttachedImage.opened(url, readOnly: false, tools: tools) { image in
            let boot = try await container(on: image, layout.bootContainer), recovery = try await container(on: image, layout.recovery)
            for volume in Self.bootVolumes { try await add(volume.name, letter: volume.letter, to: boot) }
            try await add("Recovery", letter: "R", to: recovery)
            try await tools.run(["/sbin/newfs_apfs", "-v", layout.macOS.name, "/dev/" + image.partition(layout.number(of: layout.macOS))], or: "The volume “\(layout.macOS.name)” couldn’t be made.")
            // Beside macOS and not in a partition of its own: when the volume is deleted, macOS gets the room
            let main = try await container(on: image, layout.macOS)
            try await add(InstallSource.volumeName, letter: nil, to: main)
            try await image.mounted(volume(InstallSource.volumeName, in: main)) { folder in
                try InstallSource.copy(package, to: folder, progress: progress)
                Self.removeTraces(in: folder)
            }
            try await image.mounted(volume("iSCPreboot", in: boot)) { folder in
                try writeStub(in: folder)
                Self.removeTraces(in: folder)
            }
        }
        guard try changeSuperblocks("APSB", { block in
            let name = Data(block[704..<960].prefix { $0 != 0 })
            guard let volume = Self.bootVolumes.first(where: { $0.letter == nil && Data($0.name.utf8) == name }) else { return false }
            block.write(volume.role.littleEndian, at: 964)
            return true
        }) >= 2 else { throw Failure(errorDescription: "The volumes of the boot container weren’t found in the image.") }
        try check()
    }

    /// On a busy Mac macOS sometimes doesn't see a new container in time, and diskutil gives up (-69499). Up to three times, each from the beginning.
    static func patiently(pause: Duration = .seconds(3), _ work: () async throws -> Void) async throws {
        for attempt in 1...3 {
            do { return try await work() } catch let failure as AttachedImage.Failure {
                if attempt == 3 { throw failure }
                try await Task.sleep(for: pause)
            }
        }
    }

    /// Reads what was made out of the bytes, as Apple's installer and our loader will find it.
    func check() throws {
        let file = try DriveFile(url), containers = try [layout.bootContainer, layout.macOS, layout.recovery].map { try APFSContainer(file, at: $0) }
        let wanted: [[(String, UInt16, UInt64)]] = [Self.bootVolumes.map { ($0.name, $0.role, $0.name == "iSCPreboot" ? (restoreVersion == nil ? 1 : 2) : 0) }, [(layout.macOS.name, Role.none, 0), (InstallSource.volumeName, Role.none, 1)], [("Recovery", Role.recovery, 0)]]
        for (container, wanted) in zip(containers, wanted) {
            guard container.volumes.count == wanted.count, container.maximum >= wanted.count else { throw Failure(errorDescription: "The image doesn’t have the volumes that it should have.") }
            for (volume, wanted) in zip(container.volumes, wanted) where (volume.name, volume.role, volume.files) != wanted { throw Failure(errorDescription: "The volume “\(wanted.0)” in the image isn’t as it should be.") }
        }
    }

    private func write(_ table: PartitionTable) throws {
        let file = try DriveFile(url, writable: true)
        try file.write(table)
        try file.finish()
    }

    // MARK: Containers and volumes

    private func containers(_ arguments: [String] = []) async throws -> [[String: Any]] {
        AttachedImage.plist(try await tools.read(["/usr/sbin/diskutil", "apfs", "list", "-plist"] + arguments, or: "The APFS containers of the image can’t be read."))?["Containers"] as? [[String: Any]] ?? []
    }

    /// The drive that macOS shows for the container on this partition, such as disk10. It takes a moment to come.
    private func container(on image: AttachedImage, _ partition: PartitionTable.Partition) async throws -> String {
        let store = image.partition(layout.number(of: partition))
        for attempt in 1...40 {
            for container in try await containers() where (container["PhysicalStores"] as? [[String: Any]])?.compactMap({ $0["DeviceIdentifier"] as? String }) == [store] {
                if let reference = container["ContainerReference"] as? String { return reference }
            }
            // A busy Mac can miss a new container altogether. It looks again when somebody who could have written closes the partition
            if attempt % 5 == 0 { close(open("/dev/" + store, O_RDWR | O_CLOEXEC)) }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure(errorDescription: "macOS doesn’t find the APFS container “\(partition.name)” on the image.")
    }

    private func add(_ name: String, letter: String?, to container: String) async throws {
        try await tools.run(["/usr/sbin/diskutil", "apfs", "addVolume", container, "APFS", name] + (letter.map { ["-role", $0] } ?? []) + ["-nomount"], or: "The volume “\(name)” couldn’t be made.")
    }

    private func volume(_ name: String, in container: String) async throws -> String {
        let volumes = try await containers([container]).filter { $0["ContainerReference"] as? String == container }.flatMap { $0["Volumes"] as? [[String: Any]] ?? [] }
        guard let device = volumes.first(where: { $0["Name"] as? String == name })?["DeviceIdentifier"] as? String else { throw Failure(errorDescription: "The volume “\(name)” isn’t on the image.") }
        return device
    }

    // MARK: Files

    /// Apple's installer ends itself if there is no file at the place of the boot container's ticket. What is in it doesn't matter to it: this is random and no ticket.
    private func writeStub(in folder: URL) throws {
        let manager = FileManager.default, last = folder.appending(path: "SFR/current"), file = last.appending(path: "apticket.der")
        try manager.createDirectory(at: last, withIntermediateDirectories: true)
        var random = SystemRandomNumberGenerator()
        try Data((0..<256).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } }).write(to: file)
        // Apple's start page wants to know which macOS the ticket is for
        let version = last.appending(path: "RestoreVersion.plist")
        if let restoreVersion { try restoreVersion.write(to: version) }
        for (item, mode) in [(folder.appending(path: "SFR"), 0o755), (last, 0o755), (file, 0o644)] + (restoreVersion == nil ? [] : [(version, 0o644)]) { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: item.path) }
    }

    /// What macOS itself leaves on a volume that it opens.
    private static func removeTraces(in folder: URL) {
        for name in [".fseventsd", ".Spotlight-V100", ".Trashes"] { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
    }

    // MARK: Superblocks

    /// Changes every whole superblock of one kind in the boot container, the older copies too, and gives back how many. The image must not be attached.
    private func changeSuperblocks(_ mark: String, _ change: (inout Data) -> Bool) throws -> Int {
        let file = try DriveFile(url, writable: true), partition = layout.bootContainer, mark = Data(mark.utf8), step = Int(DriveLayout.mebibyte)
        var changed = 0
        for start in stride(from: 0, to: partition.size, by: step) {
            let part = try file.read(step, at: partition.start + start)
            for at in stride(from: 0, to: step, by: APFSContainer.blockSize) where part[at + 32..<at + 36] == mark {
                var block = part.subdata(in: at..<at + APFSContainer.blockSize)
                // Another checksum: no superblock, or one that was only half written
                guard UInt64(littleEndian: block.read(UInt64.self, at: 0)) == APFSContainer.checksum(block), change(&block) else { continue }
                block.write(APFSContainer.checksum(block).littleEndian, at: 0)
                try file.write(block, at: start + Int64(at), in: partition)
                changed += 1
            }
        }
        try file.finish()
        return changed
    }
}

nonisolated extension AttachedImage {
    /// Runs `work` with the image attached. It is detached in every case, and before that nothing else goes on. After an error the file is of no use any more.
    static func opened(_ url: URL, readOnly: Bool, tools: DiskTools, _ work: (AttachedImage) async throws -> Void) async throws {
        // Not to be cut off in the middle: macOS would have the drive, and nobody would know which one it is
        let image = try await Task.detached { try await attach(url, readOnly: readOnly, tools: tools) }.value
        do {
            try Task.checkCancellation()
            try await work(image)
            try await image.detach()
        } catch {
            // The file will be deleted, so nothing on it has to be saved, and nobody is asked who still has a file on it open
            await Task.detached { try? await tools.run(["/usr/bin/hdiutil", "detach", "-force", "/dev/\(image.disk)"], tries: 3, or: "") }.value
            throw error
        }
    }
}

nonisolated extension InstallSource {
    /// Copies Apple's package and compares the copy: Apple's installer refuses one that differs in a single byte.
    /// - Parameter progress: 0 to 1 while it copies, and to 2 while it compares.
    static func copy(_ package: URL, to folder: URL, progress: (Double) -> Void) throws {
        func check(_ result: Int, _ doing: String) throws -> Int {
            guard result >= 0 else { throw APFSContainers.Failure(errorDescription: "Apple’s installer couldn’t be \(doing): \(String(cString: strerror(errno))).") }
            return result
        }
        let source = try Int32(check(Int(open(package.path, O_RDONLY | O_CLOEXEC)), "opened")); defer { close(source) }
        let copy = try Int32(check(Int(open(folder.appending(path: packageName).path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o644)), "copied")); defer { close(copy) }
        var info = stat()
        _ = try check(Int(fstat(source, &info)), "read")
        let size = info.st_size, share = 1 / Double(max(size, 1))
        // Not through macOS's memory: it would push out everything else, and the comparison would see only what is still in there
        for file in [source, copy] { _ = fcntl(file, F_NOCACHE, 1) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 8 << 20, alignment: 1 << 14); defer { buffer.deallocate() }

        func pass(_ file: Int32, _ doing: String, _ each: (UnsafeRawBufferPointer) throws -> Void) throws -> SHA256Digest {
            var hash = SHA256(), done: Int64 = 0
            while true {
                try Task.checkCancellation()
                let count = try check(pread(file, buffer.baseAddress, buffer.count, done), doing)
                if count == 0 { break }
                let part = UnsafeRawBufferPointer(rebasing: buffer[..<count])
                hash.update(bufferPointer: part)
                try each(part)
                done += Int64(count)
                progress((doing == "copied" ? 0 : 1) + min(Double(done) * share, 1))
            }
            guard done == size, size > 0 else { throw APFSContainers.Failure(errorDescription: "Apple’s installer “\(package.lastPathComponent)” changed while it was copied, or it is empty.") }
            return hash.finalize()
        }
        let original = try pass(source, "copied") { part in
            var written = 0
            while written < part.count { written += try check(Darwin.write(copy, part.baseAddress.map { $0 + written }, part.count - written), "copied") }
        }
        _ = try check(Int(fchmod(copy, 0o644)), "copied")
        _ = try check(Int(fsync(copy)), "copied")
        guard try pass(copy, "compared", { _ in }) == original else { throw APFSContainers.Failure(errorDescription: "The copy of Apple’s installer differs from the original. This Mac’s disk or memory may have a fault.") }
    }
}

/// An APFS container as its own bytes describe it, after Apple's "Apple File System Reference". Nothing has to be attached to read it.
nonisolated struct APFSContainer: Sendable {
    struct Volume: Hashable, Sendable {
        let name: String
        let role: UInt16
        let files, folders: UInt64
        let isEncrypted: Bool
    }

    static let blockSize = 4096

    let blocks: UInt64
    /// So many volumes it may have.
    let maximum: Int
    /// In the order in which they were made.
    let volumes: [Volume]

    init(_ file: DriveFile, at partition: PartitionTable.Partition) throws {
        let damaged = APFSContainers.Failure(errorDescription: "The APFS container “\(partition.name)” in the image is damaged.")
        func number<T: FixedWidthInteger>(_: T.Type, _ block: Data, _ at: Int) throws -> T {
            guard at >= 0, at + MemoryLayout<T>.size <= block.count else { throw damaged }
            return T(littleEndian: block.read(T.self, at: at))
        }
        func raw(_ number: UInt64) throws -> Data {
            guard number < UInt64(partition.size) / UInt64(Self.blockSize) else { throw damaged }
            return try file.read(Self.blockSize, at: partition.start + Int64(number) * Int64(Self.blockSize))
        }
        func isWhole(_ block: Data, _ mark: String) throws -> Bool { try block[32..<36] == Data(mark.utf8) && number(UInt64.self, block, 0) == Self.checksum(block) }
        func whole(_ place: UInt64) throws -> Data {
            let block = try raw(place)
            guard try number(UInt64.self, block, 0) == Self.checksum(block) else { throw damaged }
            return block
        }

        // The first block may be old. The newest copy lies in a ring behind it
        var newest = try raw(0)
        guard try isWhole(newest, "NXSB"), try number(UInt32.self, newest, 36) == UInt32(Self.blockSize) else { throw damaged }
        let ring = try number(UInt64.self, newest, 112), length = try number(UInt32.self, newest, 104)
        guard length <= 1 << 16, ring < 1 << 48 else { throw damaged }
        for index in 0..<UInt64(length) {
            let block = try raw(ring + index)
            if try isWhole(block, "NXSB"), try number(UInt64.self, block, 16) > number(UInt64.self, newest, 16) { newest = block }
        }
        blocks = try number(UInt64.self, newest, 40)
        maximum = try Int(number(UInt32.self, newest, 180))
        guard blocks == UInt64(partition.size) / UInt64(Self.blockSize), maximum <= 100 else { throw damaged }

        // The volumes are named by numbers. A tree says where the newest block of each number lies: its keys are number and transaction, in order
        let transaction = try number(UInt64.self, newest, 16), tree = try number(UInt64.self, whole(number(UInt64.self, newest, 160)), 48)
        func place(of object: UInt64) throws -> UInt64 {
            var node = try whole(tree)
            for _ in 0..<8 {
                let flags = try number(UInt16.self, node, 32), count = try number(UInt32.self, node, 36), entries = try 56 + Int(number(UInt16.self, node, 40)), keys = try entries + Int(number(UInt16.self, node, 42))
                let values = Self.blockSize - (flags & 1 != 0 ? 40 : 0)
                guard flags & 4 != 0, count <= 1024 else { throw damaged }
                var found: Int?
                for index in 0..<Int(count) {
                    let key = try keys + Int(number(UInt16.self, node, entries + 4 * index)), own = try number(UInt64.self, node, key)
                    guard try (own, number(UInt64.self, node, key + 8)) <= (object, transaction) else { break }
                    if flags & 2 == 0 || own == object { found = try values - Int(number(UInt16.self, node, entries + 4 * index + 2)) }
                }
                guard let found else { throw damaged }
                if flags & 2 != 0 { return try number(UInt64.self, node, found + 8) }
                node = try whole(number(UInt64.self, node, found))
            }
            throw damaged
        }
        volumes = try (0..<maximum).compactMap { index in
            let object = try number(UInt64.self, newest, 184 + 8 * index)
            if object == 0 { return nil }
            let block = try raw(place(of: object))
            guard try isWhole(block, "APSB") else { throw damaged }
            return try Volume(name: String(decoding: block[704..<960].prefix { $0 != 0 }, as: UTF8.self), role: number(UInt16.self, block, 964), files: number(UInt64.self, block, 184), folders: number(UInt64.self, block, 192),
                              isEncrypted: number(UInt64.self, block, 264) & 1 == 0)
        }
    }

    /// The checksum in the first eight bytes of a block, over all that follows them: Fletcher's, with 64 bits.
    static func checksum(_ block: Data) -> UInt64 {
        block.withUnsafeBytes { bytes in
            var low: UInt64 = 0, high: UInt64 = 0
            // No overflow: a block has only 1022 numbers
            for at in stride(from: 8, to: min(bytes.count, blockSize) - 3, by: 4) {
                low += UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
                high += low
            }
            let modulus: UInt64 = 0xFFFF_FFFF
            low %= modulus; high %= modulus
            let first = modulus - (low + high) % modulus
            return (modulus - (low + first) % modulus) << 32 | first
        }
    }
}

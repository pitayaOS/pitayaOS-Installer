import Foundation

/// How the drive is divided. The order is a Mac's, with partitions of ours behind the boot container: what the board's firmware starts from, the settings if the board has no chip for them, and Recovery's disk, which our loader puts into memory.
nonisolated struct DriveLayout: Sendable {
    static let mebibyte: Int64 = 1 << 20
    /// Our partitions take 8.8 GB, Apple's package 18.4 and the installed macOS 26.7.5 some 33. The first common size with ample room beside that is 120 GB; how much Apple's installer needs for its work nobody has measured.
    /// Many cards that are sold as 128 GB have less than 128,000,000,000 bytes.
    static let smallestDrive: Int64 = 120_000_000_000
    /// Our loader reads no others.
    static let sector = 512

    enum Kind {
        static let bootContainer = UUID(uuidString: "69646961-6700-11AA-AA11-00306543ECAC")!
        static let firmware = UUID(uuidString: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B")!
        static let apfs = UUID(uuidString: "7C3457EF-0000-11AA-AA11-00306543ECAC")!
        static let recovery = UUID(uuidString: "52637672-7900-11AA-AA11-00306543ECAC")!
        /// An ordinary partition, as any system may use it.
        static let plain = UUID(uuidString: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")!
    }

    /// With the types that the finished drive has.
    let table: PartitionTable
    let bootContainer, firmware, recoveryImage, macOS, recovery: PartitionTable.Partition
    /// Nil: a chip has the settings. Nobody looks for a partition by its number, so the ones behind it may move.
    let settings: PartitionTable.Partition?

    /// FIRMWARE has room for two versions of our files, the one that runs and the next one, some 220 MB each today. It can never grow: other partitions lie right behind it.
    init(size: Int64, settings place: SettingsPlace = .chip) throws {
        guard size % Int64(Self.sector) == 0 else { throw PartitionTable.Failure(errorDescription: "A drive has a multiple of \(Self.sector) bytes, and \(size.formatted()) isn’t one.") }
        guard size >= Self.smallestDrive else { throw PartitionTable.Failure(errorDescription: "The drive is too small. macOS and its installer need one of at least \(Self.smallestDrive / 1_000_000_000) GB.") }
        let unit = Self.mebibyte, end = (size - Int64(PartitionTable.entryBytes + Self.sector)) / unit * unit
        bootContainer = .init(name: "iBootSystemContainer", type: Kind.bootContainer, start: unit, size: 200 * unit)
        firmware = .init(name: "FIRMWARE", type: Kind.firmware, start: bootContainer.end, size: 1024 * unit)
        settings = place == .chip ? nil : .init(name: SettingsStore.name, type: SettingsStore.type, start: firmware.end, size: Int64(SettingsStore.size))
        recoveryImage = .init(name: RecoveryPartition.name, type: RecoveryPartition.type, start: settings?.end ?? firmware.end, size: RecoveryPartition.size)
        recovery = .init(name: "Recovery", type: Kind.recovery, start: end - 5120 * unit, size: 5120 * unit)
        macOS = .init(name: "Macintosh HD", type: Kind.apfs, start: recoveryImage.end, size: recovery.start - recoveryImage.end)
        table = try PartitionTable(size: size, sector: Self.sector, partitions: [bootContainer, firmware, settings, recoveryImage, macOS, recovery].compactMap(\.self))
    }

    /// The numbers that diskutil and the partition table count with.
    func number(of partition: PartitionTable.Partition) -> Int { (table.partitions.firstIndex(of: partition) ?? -1) + 1 }

    /// What has to be written also where it is only zeros. An old drive may still have Apple's structures there, and they must not be taken for the new ones.
    var complete: [Range<Int64>] {
        [0..<Self.mebibyte] + [bootContainer, firmware, settings, recoveryImage].compactMap { $0.map { $0.start..<$0.end } } + [macOS.start..<macOS.start + 64 * Self.mebibyte, recovery.start..<recovery.end, recovery.end..<table.size]
    }
}

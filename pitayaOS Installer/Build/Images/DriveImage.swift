import CryptoKit
import Foundation

/// A file that stands for a whole drive. It has the drive's full size, but takes only as much room as was written to it.
/// Written once to a drive of exactly this size, it holds everything: a board starts Recovery from it, and Apple's installer installs macOS from the drive onto the drive.
///
/// It has parts of Apple's in it, so it is for its maker's own drive and not to be passed on.
nonisolated struct DriveImage: Sendable {
    let url: URL
    let size: Int64
    let manifest: DriveManifest

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Makes a new one. A file that is there already is never replaced, and if something goes wrong or the build is cancelled, nothing is left.
    /// - Parameter progress: what is being done, and the share of the whole that is done, 0 to 1.
    @concurrent static func make(_ parts: InstallerParts, size: Int64, at url: URL, tools: DiskTools, progress: @Sendable (String, Double) -> Void) async throws -> DriveImage {
        let layout = try DriveLayout(size: size, settings: parts.settings), firmware = try contents(ofFirmware: layout.firmware, parts)
        try checkRoom(for: parts, in: url.deletingLastPathComponent())
        let file = try DriveFile(creating: url, size: size)
        do {
            // How long each step takes, in bytes that are copied in the same time. Those of the first step are for diskutil, which takes some seconds
            let package = Double(try bytes(of: parts.installerPackage)), recovery = Double(try bytes(of: parts.recoveryDisk)), first = 8e9, whole = first + 3 * package + 2 * recovery
            progress("Making the volumes", 0)
            let containers = APFSContainers(url: url, layout: layout, tools: tools, restoreVersion: parts.restoreVersion)
            try await containers.make(package: parts.installerPackage) { done in
                progress(done < 1 ? "Copying Apple’s installer" : "Comparing the copy of Apple’s installer", (first + done * package) / whole)
            }
            progress("Writing FIRMWARE and Recovery", (first + 2 * package) / whole)
            try file.writeSkippingZeros(firmware, in: layout.firmware)
            if let settings = layout.settings { try SettingsStore.layOut(write: { try file.write($0, at: Int64($1), in: settings) }, finish: file.finish, read: { try file.read($0.count, at: settings.start + Int64($0.lowerBound)) }) }
            try file.finish()
            try await RecoveryPartition.write(disk: parts.recoveryDisk, to: FileHandle(forUpdating: url), at: layout.recoveryImage.start, size: layout.recoveryImage.size)
            try Task.checkCancellation()
            // The final types come last: with them this Mac is not to change the image any more
            try file.write(layout.table)
            try file.finish()
            try await check(url, layout: layout, firmware: firmware, recoveryDisk: parts.recoveryDisk)
            try containers.check()
            let manifest = try DriveManifest(file, sector: DriveLayout.sector, complete: layout.complete) { progress("Checking the disk image", (whole - (1 - $0) * (package + recovery)) / whole) }
            return DriveImage(url: url, size: size, manifest: manifest)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Compares what lies outside of the APFS containers with what it was made of. The list of checksums can't replace this: it is made of whatever is in the image.
    static func check(_ url: URL, layout: DriveLayout, firmware: Data, recoveryDisk: URL) async throws {
        let file = try DriveFile(url), table = layout.table
        guard try file.read(table.beginning.count, at: 0) == table.beginning, try file.read(table.ending.count, at: table.endingStart) == table.ending else { throw Failure(errorDescription: "The partition table wasn’t written correctly to the image.") }
        guard try file.read(firmware.count, at: layout.firmware.start) == firmware else { throw Failure(errorDescription: "The partition “\(layout.firmware.name)” wasn’t written correctly to the image.") }
        if let settings = layout.settings {
            guard try SettingsStore.isNew(file.read(SettingsStore.size, at: settings.start)) else { throw Failure(errorDescription: "The partition for the settings wasn’t written correctly to the image.") }
        }
        try await RecoveryPartition.check(FileHandle(forReadingFrom: url), at: layout.recoveryImage.start, size: layout.recoveryImage.size, disk: recoveryDisk)
    }

    // MARK: FIRMWARE

    /// The loader looks for the second one under just this name.
    private static let startImageName = "macos.img", recoveryImageName = "recovery.img"

    /// What the board's own firmware is told.
    /// The first line names our loader, and the second one only keeps room: a longer name takes its place from there, so that a change is one sector of a file that keeps its length.
    static let boardConfiguration = """
        kernel=\(startImageName)
        \(String(repeating: "#", count: 40))
        # Our loader, with the kernel, the drivers and the trees in it, is named in the first line

        # Raspberry Pi 5: macOS from this drive. Read by the board's own firmware at every start.
        # Made by pitayaOS Installer. Nothing here belongs to one board.

        arm_64bit=1
        # \(startImageName) is no Linux: no check for one, and nothing loaded beside it
        os_check=0
        auto_initramfs=0

        # The screen as the drivers expect it: 32 bits for each pixel, no border
        max_framebuffers=2
        framebuffer_depth=32
        framebuffer_ignore_alpha=1
        disable_overscan=1
        dtoverlay=vc4-kms-v3d

        # RP1 (USB, network, the header's pins) stays as the firmware has set it up
        pciex4_reset=0
        # The tree says that the board's own boot flash is switched off
        dtoverlay=nospi10

        # The serial console on the header: pin 8 sends, pin 10 receives, 115200 8N1
        enable_rp1_uart=1
        dtparam=uart0_console

        """

    /// The whole file system. Its serial number is random, like every other identifier on the drive.
    static func contents(ofFirmware partition: PartitionTable.Partition, _ parts: InstallerParts) throws -> Data {
        let sum = SHA256.hash(data: parts.setupPackage).map { String(format: "%02x", $0) }.joined()
        let own = [FATVolume.File(path: "config.txt", contents: Data(boardConfiguration.utf8)), .init(path: Loader.settingsFile, contents: Loader.settingsFileContents(parts.settings)), .init(path: startImageName, contents: parts.startImage)]
            + [parts.recoveryImage.map { FATVolume.File(path: recoveryImageName, contents: $0) }, parts.passwordPage.map { FATVolume.File(path: PasswordPage.fileName, contents: $0) }].compactMap(\.self)
        // PitayaSetup looks for these two on every partition when macOS starts for the first time
        let setup = [FATVolume.File(path: SetupPackage.path, contents: parts.setupPackage), .init(path: SetupPackage.sumPath, contents: Data("\(sum)  package.tgz\n".utf8))] + (parts.wifiFile.map { [.init(path: FirstSettings.wifiPath, contents: $0)] } ?? [])
        let board = parts.firmwareFiles.sorted { $0.key < $1.key }.map { FATVolume.File(path: $0.key, contents: $0.value) }
        return try FATVolume(label: partition.name, size: partition.size, sector: DriveLayout.sector, files: own + board + setup).contents()
    }

    // MARK: Room

    private static func bytes(of file: URL) throws -> Int64 {
        guard let size = try FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path)[.size] as? NSNumber else { throw Failure(errorDescription: "The size of “\(file.lastPathComponent)” can’t be read.") }
        return size.int64Value
    }

    private static func checkRoom(for parts: InstallerParts, in folder: URL) throws {
        let values = try folder.resourceValues(forKeys: [.volumeSupportsSparseFilesKey])
        guard values.volumeSupportsSparseFiles == true else { throw Failure(errorDescription: "The disk image can’t be saved in “\(folder.lastPathComponent)”: there it would take as much room as the whole drive. Choose a folder on a disk with APFS.") }
        // Apple's programs write some MB beside the files
        let needed = try bytes(of: parts.installerPackage) + bytes(of: parts.recoveryDisk) + Int64(parts.startImage.count + (parts.recoveryImage?.count ?? 0) + parts.setupPackage.count + (parts.passwordPage?.count ?? 0)) + 256 << 20
        if let free = try freeRoom(in: folder), free < needed {
            throw Failure(errorDescription: "The disk image takes \(needed.formatted(.byteCount(style: .file))), and in “\(folder.lastPathComponent)” only \(free.formatted(.byteCount(style: .file))) are free.")
        }
    }

    /// The first number also counts what macOS would clear away for us. But on other drives than the Mac's own it can be 0, however much is free.
    static func freeRoom(in folder: URL) throws -> Int64? {
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return [values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init)].compactMap { $0 }.max()
    }
}

/// The file of a drive, read and written at given places and never beyond them.
nonisolated final class DriveFile: Sendable {
    let url: URL
    let size: Int64
    private let descriptor: Int32

    /// Makes a new file that takes no room yet.
    init(creating url: URL, size: Int64) throws {
        (self.url, self.size) = (url, size)
        descriptor = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw DriveImage.Failure(errorDescription: errno == EEXIST ? "“\(url.lastPathComponent)” is there already. It isn’t replaced: delete it or choose another folder." : "“\(url.lastPathComponent)” couldn’t be made: \(String(cString: strerror(errno))).")
        }
        guard ftruncate(descriptor, size) == 0 else {
            let failure = failure("made")
            unlink(url.path)
            throw failure
        }
    }

    init(_ url: URL, writable: Bool = false) throws {
        self.url = url
        descriptor = open(url.path, (writable ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC)
        size = descriptor < 0 ? 0 : lseek(descriptor, 0, SEEK_END)
        guard descriptor >= 0, size >= 0 else { throw failure("opened") }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    private func failure(_ done: String) -> DriveImage.Failure { .init(errorDescription: "“\(url.lastPathComponent)” couldn’t be \(done): \(String(cString: strerror(errno))).") }

    func read(_ count: Int, at offset: Int64) throws -> Data {
        guard count >= 0, count <= size else { throw DriveImage.Failure(errorDescription: "Something would be read behind the end of the drive.") }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try read(into: $0, at: offset) }
        return data
    }

    /// Fills the whole buffer.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        guard offset >= 0, offset <= size - Int64(buffer.count) else { throw DriveImage.Failure(errorDescription: "Something would be read behind the end of the drive.") }
        var done = 0
        while done < buffer.count {
            let count = pread(descriptor, buffer.baseAddress.map { $0 + done }, buffer.count - done, offset + Int64(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw failure("read") }
            done += count
        }
    }

    /// Both copies of the table.
    func write(_ table: PartitionTable) throws {
        guard table.size == size else { throw DriveImage.Failure(errorDescription: "The partition table is for a drive of another size.") }
        try table.beginning.withUnsafeBytes { try write($0, at: 0) }
        try table.ending.withUnsafeBytes { try write($0, at: table.endingStart) }
    }

    /// - Parameter offset: counted from the beginning of the partition.
    func write(_ data: Data, at offset: Int64 = 0, in partition: PartitionTable.Partition) throws {
        try check(data, offset, partition)
        try data.withUnsafeBytes { try write($0, at: partition.start + offset) }
    }

    /// Only for a partition that nothing was written to: there the zeros are already, and take no room.
    func writeSkippingZeros(_ data: Data, at offset: Int64 = 0, in partition: PartitionTable.Partition) throws {
        try check(data, offset, partition)
        try data.withUnsafeBytes { bytes in
            for start in stride(from: 0, to: bytes.count, by: Int(DriveLayout.mebibyte)) {
                let part = UnsafeRawBufferPointer(rebasing: bytes[start..<min(start + Int(DriveLayout.mebibyte), bytes.count)])
                if !part.isZero { try write(part, at: partition.start + offset + Int64(start)) }
            }
        }
    }

    private func check(_ data: Data, _ offset: Int64, _ partition: PartitionTable.Partition) throws {
        guard offset >= 0, offset <= partition.size - Int64(data.count), partition.start >= 0, partition.end <= size else { throw DriveImage.Failure(errorDescription: "The contents of “\(partition.name)” are larger than the partition.") }
    }

    private func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < bytes.count {
            let count = pwrite(descriptor, bytes.baseAddress.map { $0 + done }, min(bytes.count - done, 1 << 30), offset + Int64(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw failure("written") }
            done += count
        }
    }

    /// Brings all that was written to the disk. Only then others see it for certain.
    func finish() throws { if fsync(descriptor) != 0 { throw failure("written") } }

    /// Where the file holds something. The rest are holes, which read as zeros.
    func dataRanges() throws -> [Range<Int64>] {
        var ranges: [Range<Int64>] = [], at: Int64 = 0
        while at < size {
            let start = lseek(descriptor, at, SEEK_DATA)
            if start < 0, errno == ENXIO { break }   // only a hole is left
            guard start >= at, case let end = lseek(descriptor, start, SEEK_HOLE), end > start else { throw failure("read") }
            ranges.append(start..<end)
            at = end
        }
        return ranges
    }
}

nonisolated extension UnsafeRawBufferPointer {
    /// Whether all bytes are zero: the first one is, and each is like the one before it.
    var isZero: Bool {
        guard let start = baseAddress, count > 0 else { return true }
        return self[0] == 0 && memcmp(start, start + 1, count - 1) == 0
    }
}

nonisolated extension UnsafeMutableRawBufferPointer {
    var isZero: Bool { UnsafeRawBufferPointer(self).isZero }
}

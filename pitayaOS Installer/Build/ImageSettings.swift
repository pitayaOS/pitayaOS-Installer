import Foundation

/// The drive that disk images are made for. The images fit only a drive of exactly this size and sector size.
nonisolated struct ImageSettings: Hashable, Sendable {
    enum Size: Hashable, Sendable {
        /// A drive that is sold with this many GB.
        case standard(Int)
        case custom
    }

    static let standardSizes = [120, 128, 256, 500, 512, 1000, 1024, 2000, 2048]
    /// Our loader reads no others.
    static let sectorSizes = [DriveLayout.sector]

    var size: Size = .standard(256)
    var customBytes = ""
    var sectorSize = DriveLayout.sector
    var folder: URL = .downloadsDirectory

    var bytes: Int64? {
        switch size {
        case .standard(let gigabytes): Self.bytes(ofStandard: gigabytes)
        case .custom: Int64(customBytes.filter { !$0.isWhitespace && $0 != "," && $0 != "." })
        }
    }

    var folderExists: Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// What is wrong with the size, for a system that needs a drive of at least so many bytes.
    func problem(minimum: Int64) -> String? {
        guard let bytes else { return customBytes.isEmpty ? "Enter the size in bytes, as shown by “diskutil info”." : "Enter the size as a number of bytes." }
        let minimum = max(minimum, DriveLayout.smallestDrive)
        if bytes < minimum { return "The drive needs at least \(minimum.formatted()) bytes." }
        if !Self.sectorSizes.contains(sectorSize) { return "Boards can’t start from a drive with sectors of \(sectorSize) bytes yet." }
        if bytes % Int64(sectorSize) != 0 { return "The size has to be a multiple of the sector size." }
        return nil
    }

    /// The makers of drives agreed on the exact size that goes with a number of GB (IDEMA LBA1-03).
    static func bytes(ofStandard gigabytes: Int) -> Int64 {
        (97_696_368 + 1_953_504 * (Int64(gigabytes) - 50)) * 512
    }
}

import Foundation

/// The starts of one installation. All of them come from the same image; the loader chooses.
nonisolated enum StartStage: Int, CaseIterable, Sendable {
    case recovery, update, firstStart, macOS
}

/// In the lists they have the names from above.
nonisolated extension StartStage: Decodable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer(), name = try container.decode(String.self)
        guard let stage = Self.allCases.first(where: { "\($0)" == name }) else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "“\(name)” is no start of an installation.") }
        self = stage
    }
}

/// Our loader planckBoot, and the program in front of it that the board's firmware starts.
nonisolated struct Loader: Hashable, Sendable {
    /// Flat, for the address 0x41000000.
    let binary: Data
    /// A multiple of 64 bytes. The table of the pieces follows it at once.
    let head: Data

    /// The file on FIRMWARE that says where the settings lie. It belongs to the loader: another version may look for another name.
    static let settingsFile = "planck.txt"
    static func settingsFileContents(_ place: SettingsPlace) -> Data { Data("settings=\(place.rawValue)\n".utf8) }
}

/// Where macOS keeps its settings, and Apple's installer the firmware that it signs for the board. In the loader's words.
nonisolated enum SettingsPlace: String, Sendable {
    /// A flash chip W25Q128 at the header.
    case chip
    /// A partition of the drive stands in for it: SettingsStore.
    case partition
}

/// The volume that has Apple's installation package. Its name stands in Recovery as well, in a link: both come from here.
nonisolated enum InstallSource {
    /// Apple's window offers it as a place for macOS beside "Macintosh HD". So its name says what it is.
    static let volumeName = "Do Not Install Here"
    /// Apple's installer looks for the package under this name.
    static let packageName = "SharedSupport.dmg"
    static let linkTarget = "/Volumes/\(volumeName)/\(packageName)"
}

/// All that the image of a drive is made of. Nothing in it belongs to one board.
nonisolated struct InstallerParts: Sendable {
    /// Such as 25G450. Apple's package, the kernel collection and Recovery have to be of this one build.
    let build: String
    /// The file that the firmware loads: head, loader, kernel, kexts and device trees.
    let startImage: Data
    /// The same for Recovery and the installer's second stage, if they have drivers of their own. Our loader reads it.
    var recoveryImage: Data? = nil
    /// Recovery's raw disk with our additions.
    let recoveryDisk: URL
    /// Apple's InstallAssistant.pkg, unchanged.
    let installerPackage: URL
    /// Apple's RestoreVersion.plist of the same macOS, for the boot container.
    var restoreVersion: Data? = nil
    /// What the board's firmware wants beside it: paths on FIRMWARE, such as overlays/nospi10.dtbo, and their contents.
    let firmwareFiles: [String: Data]
    /// package.tgz with the graphics files and Pi Settings.
    let setupPackage: Data
    /// Name and key of a Wi-Fi network. The board takes this file away when it has read it.
    var wifiFile: Data? = nil
    /// The file for FileVault's password page.
    var passwordPage: Data? = nil
    var settings = SettingsPlace.chip
}

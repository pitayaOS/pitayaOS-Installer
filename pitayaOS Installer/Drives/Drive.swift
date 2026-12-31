import Foundation

/// A whole drive that is connected to this Mac.
nonisolated struct Drive: Identifiable, Hashable, Sendable {
    enum Problem: Hashable, Sendable {
        case startupDisk, holdsComponent, readOnly, tooSmall, sectors, notNVMe, severalBoards

        var text: String {
            switch self {
            case .startupDisk: "In use by this Mac"
            case .holdsComponent: "Holds a chosen component"
            case .readOnly: "Read-only"
            case .tooSmall: "Too small"
            case .sectors: "Sectors not supported"
            case .notNVMe: "Only the SSD can be used"
            case .severalBoards: "Connect only one Raspberry Pi"
            }
        }
    }

    /// The registry's number of this connection. Unlike `bsdName`, it is never given to another drive.
    let id: UInt64
    let bsdName: String
    /// What it is, and not what is on it: a volume may be called like one on everybody's Mac.
    let name: String
    let size: Int64
    let blockSize: Int
    let problem: Problem?
    /// The file of the system's icon for this kind of drive.
    let icon: URL?
    /// The names of its volumes, without those that macOS makes for itself.
    var volumes: [String] = []
    /// macOS can't read such partitions, so nobody would see from the volumes that a whole system is on it.
    var hasLinux = false
    /// Whether a partition holds what this Mac can't read and this app doesn't know.
    var hasUnknown = false
    /// False for a new drive, and for one that another system uses as a whole.
    var hasPartitions = true
    /// The names of the volumes with a macOS on them, ours or any other.
    var macOS: [String] = []
    /// What kind of drive it is in a Raspberry Pi that is connected with a cable. Nil: it is on this Mac itself.
    var inBoard: BoardKind?
    var isInBoard: Bool { inBoard != nil }
    /// As the board's Linux calls it, such as nvme0n1.
    var nameInBoard: String?

    /// Linux names a board's drives after their place, such as nvme0n1. Our loader starts from the first kind alone.
    enum BoardKind: Hashable, Sendable {
        case ssd, card, usb
        init(maker: String) { self = maker.hasPrefix("nvme") ? .ssd : maker.hasPrefix("mmcblk") ? .card : .usb }

        var name: String { name(nil) }
        /// `number`: if there is more than one of them.
        func name(_ number: Int?) -> String {
            switch self {
            case .ssd: "SSD \(number.map { "\($0) " } ?? "")in Your Raspberry Pi"
            case .card: "SD Card in Your Pi"
            case .usb: "USB Drive in Your Pi"
            }
        }
        var symbol: String {
            switch self {
            case .ssd: "internaldrive.fill"
            case .card: "sdcard.fill"
            case .usb: "externaldrive.fill"
            }
        }
    }

    /// Whether a board might start from it: a system of its own, or a small volume with what the board's firmware looks for.
    var canStart: Bool { hasLinux || volumes.contains { ["bootfs", "boot", "system-boot", "firmware"].contains($0.lowercased()) } }

    /// In a sentence, behind “the”.
    var nameInText: String { inBoard.map { _ in name.replacingOccurrences(of: "Your", with: "your").replacingOccurrences(of: "Drive", with: "drive").replacingOccurrences(of: "Card", with: "card") } ?? "drive “\(name)”" }

    /// Another system than macOS on it. macOS can't open its files, so the user has to hear of it from us. Most drives that come here have the one that people use every day.
    var otherSystem: String? {
        guard hasLinux else { return nil }
        let names = Set(volumes.map { $0.lowercased() })
        // How the makers call the small volume that the board starts from, today and in older versions
        return !names.isDisjoint(with: ["bootfs", "boot"]) ? "Raspberry Pi OS" : names.contains("system-boot") ? "Ubuntu" : "Linux"
    }
    /// The volumes that people know, without the one that belongs to such a system.
    private var ownVolumes: [String] { volumes.filter { !macOS.contains($0) && !["FIRMWARE"].contains($0) && !(hasLinux && ["bootfs", "boot", "system-boot"].contains($0.lowercased())) } }

    /// What is on it now, in a few words.
    var contentsLine: String {
        if !macOS.isEmpty { return "Now: macOS" }
        if let otherSystem { return "Now: \(otherSystem)" }
        if let name = ownVolumes.first ?? volumes.first { return "Now: \(name)" }
        return hasUnknown ? "Now: unknown to this Mac" : hasPartitions ? "Nothing readable on it" : "No partitions on it"
    }

    /// What is lost when it is erased, in one sentence. Nil: nothing that macOS knows of.
    var contents: String? {
        let names = ownVolumes.map { "“\($0)”" }
        let all = [macOS.isEmpty ? nil : "macOS on \(macOS.map { "“\($0)”" }.formatted())", otherSystem, names.isEmpty ? nil : (names.count == 1 ? "the volume " : "the volumes ") + names.formatted(), hasUnknown ? "something that this Mac can’t read" : nil].compactMap(\.self)
        return all.isEmpty ? nil : "On it now: \(all.formatted())."
    }

    /// Whether a partition holds something that neither macOS nor this app knows, such as an encrypted Linux. `kind`: the file system that macOS has found there.
    static func isUnknown(_ content: String?, kind: String?) -> Bool {
        guard kind == nil, let content = content?.uppercased(), !content.isEmpty, !isLinux(content) else { return false }
        // Tables, containers and helpers: of Apple, of our own drives, of Windows and of PCs
        let known = ["7C3457EF", "69646961", "52637672", "EF57347C", "41504653", "48465300", "426F6F74", "C12A7328", "DDD47AC9", "50495245", "E3C9E316", "21686148"]
        return !content.hasSuffix("_PARTITION_SCHEME") && !content.hasPrefix("APPLE_") && !content.contains("EXTENDED") && !known.contains { content.hasPrefix($0) }
    }

    /// The type of a partition, as Disk Arbitration names it: from the drive's table of either kind.
    static func isLinux(_ content: String?) -> Bool {
        guard let content = content?.uppercased() else { return false }
        return content.hasPrefix("LINUX") || ["0FC63DAF-8483-4772-8E79-3D69D8477DE4", "E6D6D379-F507-44C2-A23C-238F2A3DF928", "B921B045-1DF0-41C3-AF44-4C6F280D3FAE"].contains(content)
    }

    /// What Disk Arbitration says about a disk, as far as it matters for whether the disk is offered.
    struct Description {
        var isWhole: Bool?
        var isInternal: Bool?
        var bus: String?
        var content: String?
    }

    /// Only a whole, real, external drive may ever be offered. Nothing built into the Mac is, not even a card in its own reader, and nothing for which macOS doesn't say that it is external.
    static func isOffered(_ disk: Description) -> Bool {
        let isAPFSContainer = disk.content?.uppercased() == "EF57347C-0000-11AA-AA11-00306543ECAC"
        let isDiskImage = disk.bus == "Virtual Interface" || disk.bus == "Disk Image"
        return disk.isInternal == false && disk.isWhole == true && !isAPFSContainer && !isDiskImage
    }

    /// What Raspberry Pi's own program says over USB: with it a board offers its drives to a computer. All of them, so also the card and the sticks that are in it.
    static let boardVendor = 0x0A5C, boardProduct = 0x0104

    static func problem(isWritable: Bool, isStartupDisk: Bool, inBoard: BoardKind? = nil) -> Problem? {
        if isStartupDisk { return .startupDisk }
        if let inBoard, inBoard != .ssd { return .notNVMe }
        if !isWritable { return .readOnly }
        return nil
    }

    /// A volume as macOS describes it.
    struct Volume: Hashable, Sendable {
        let name: String
        /// What APFS says that it is for. Empty for most, and for every volume that isn't of APFS.
        var roles: Set<String> = []
        /// A system and its data volume have the same one, and an older data volume beside them has another.
        var group = ""
        static let noGroup = "00000000-0000-0000-0000-000000000000"
        /// The small partition that every Mac puts on a drive. A Raspberry Pi's start partition is of the same type, under another name.
        var isEFI = false
    }

    /// The volumes that people know, and which of them hold a macOS. By what they are for, not by their names: anybody may call a volume “Data” or “Recovery”.
    static func shown(_ volumes: [Volume]) -> (volumes: [String], macOS: [String]) {
        let helpers: Set = ["Preboot", "Recovery", "VM", "Update", "xART", "Hardware"], systems = Set(volumes.filter { $0.roles.contains("System") }.map(\.group)).subtracting(["", Volume.noGroup])
        // The accounts and all their files are on the data volume. It is there alone if a system was deleted, or never finished
        func isData(_ volume: Volume) -> Bool { volume.roles.contains("Data") }
        let seen = volumes.filter { !$0.name.isEmpty && $0.roles.isDisjoint(with: helpers) && !($0.isEFI && $0.name == "EFI") && !(isData($0) && systems.contains($0.group)) }
        return (seen.map(\.name), seen.filter { $0.roles.contains("System") || isData($0) }.map(\.name))
    }
}

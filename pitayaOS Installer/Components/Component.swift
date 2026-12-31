import Foundation

nonisolated extension String {
    /// 26 of 26.7.5. Which versions of macOS pitayaOS can be built for, the lists say.
    var majorVersion: String { split(separator: ".").first.map(String.init) ?? self }
}

/// Something that the build needs and that the app cannot bring along.
nonisolated enum ComponentKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case xcode, metalToolchain, kernelDebugKit, macOS, homebrewTools, rust, radioFirmware

    var id: String { rawValue }

    /// The kind for a requirement in the lists.
    init?(requirement: String) {
        switch requirement {
        case "homebrew": self = .homebrewTools
        case "xcode", "metalToolchain", "kernelDebugKit", "macOS", "rust": self.init(rawValue: requirement)
        default: return nil
        }
    }

    /// Whether the user can say where it is. The others have one place.
    var isChoosable: Bool {
        switch self {
        case .xcode, .kernelDebugKit, .macOS, .radioFirmware: true
        case .metalToolchain, .homebrewTools, .rust: false
        }
    }

    var title: String {
        switch self {
        case .xcode: "Xcode"
        case .metalToolchain: "Metal Toolchain"
        case .kernelDebugKit: "Kernel Debug Kit"
        case .macOS: "macOS"
        case .homebrewTools: "Homebrew Tools"
        case .rust: "Rust"
        case .radioFirmware: "Radio Firmware"
        }
    }

    var detail: String {
        switch self {
        case .xcode: "The Command Line Tools alone aren’t enough"
        case .metalToolchain: "For the graphics driver’s shaders"
        case .kernelDebugKit: "For the same build as macOS"
        case .macOS: "Apple’s “Install macOS” app"
        case .homebrewTools: "For building the graphics driver"
        case .rust: "rustup, for the boot loader"
        case .radioFirmware: "From /lib/firmware/brcm of Raspberry Pi OS"
        }
    }

    var symbol: String {
        switch self {
        case .xcode: "hammer.fill"
        case .metalToolchain: "cube.fill"
        case .kernelDebugKit: "ladybug.fill"
        case .macOS: "macwindow"
        case .homebrewTools: "mug.fill"
        case .rust: "gearshape.fill"
        case .radioFirmware: "wifi"
        }
    }

    /// What to choose, and what to say when the user chose something else.
    var instruction: String {
        switch self {
        case .xcode: "Choose the Xcode app."
        case .kernelDebugKit: "Choose a file whose name ends in “.kdk”. Kernel Debug Kits are installed in /Library/Developer/KDKs."
        case .macOS: "Choose an “Install macOS” app."
        case .radioFirmware: "Choose the folder with the firmware’s files."
        case .metalToolchain, .homebrewTools, .rust: ""
        }
    }
}

nonisolated struct Component: Identifiable, Hashable, Codable, Sendable {
    let kind: ComponentKind
    let url: URL
    let name: String
    var version: String?
    /// Apple's build number, such as 25F71.
    var build: String?
    /// The version of macOS that it belongs to. Without a build it is only the one that an installer app was made for, and it may install an update of that.
    var macOSVersion: String?

    var id: URL { url }

    var title: String {
        guard let version else { return name }
        // The version says more than the name that Apple gave it, and the control has room for one of them
        let name = kind == .macOS ? "macOS" : name
        return build.map { "\(name) \(version) (\($0))" } ?? "\(name) \(version)"
    }

    /// False for a macOS or a Kernel Debug Kit with another major version than these.
    func isOne(of majors: Set<String>) -> Bool {
        guard kind == .macOS || kind == .kernelDebugKit else { return true }
        return macOSVersion.map { majors.contains($0.majorVersion) } ?? false
    }

    /// Whether this Kernel Debug Kit can belong to that macOS. Its drivers have to be of the same build. If a build is unknown,
    /// a kit with an older version is surely wrong.
    func matches(_ macOS: Component) -> Bool {
        if let build, let other = macOS.build { return build == other }
        guard let mine = macOSVersion, let theirs = macOS.macOSVersion else { return true }
        return mine.split(separator: ".").first == theirs.split(separator: ".").first && mine.compare(theirs, options: .numeric) != .orderedAscending
    }
}

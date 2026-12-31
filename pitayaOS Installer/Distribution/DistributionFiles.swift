import Foundation

// The files of the repository distribution-pitayaOS, as they are written there. Its README.md explains them.

nonisolated enum TestStatus: String, Decodable, Sendable {
    case tested, experimental, untested, planned
}

/// release.json
nonisolated struct ReleaseFile: Decodable, Sendable {
    struct MacOS: Decodable, Sendable {
        let version: String
        let build: String
        let file: String
    }

    struct Board: Decodable, Sendable {
        let manufacturer: String
        let id: String
        let name: String
        /// The macOS that it goes with, by build, and how well the two were tried together.
        var macOS: [String: TestStatus]? = nil
        let file: String?
        let picture: String?
    }

    /// It goes up only for a word that limits or replaces something: an older app would build too much then.
    static let schema = 2

    let schema: Int
    let name: String
    let release: String
    let status: String
    let macOS: [MacOS]
    let boards: [Board]
}

/// macOS/<build>.json
nonisolated struct MacOSFile: Decodable, Hashable, Sendable {
    /// Always, or only for certain projects.
    enum Needed: Decodable, Hashable, Sendable {
        case always
        case projects([String])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let projects = try? container.decode([String].self) {
                self = .projects(projects)
            } else {
                let word = try container.decode(String.self)
                guard word == "always" else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "“\(word)” in place of “always”") }
                self = .always
            }
        }
    }

    struct Requirement: Decodable, Hashable, Sendable {
        let id: String
        let build: String?
        let needed: Needed
        let packages: [String]?
        let status: TestStatus?
    }

    struct Project: Decodable, Hashable, Identifiable, Sendable {
        /// A change of ours that the public sources don't have yet. The app brings it along.
        struct Patch: Decodable, Hashable, Sendable {
            let file: String
            let sha256: String
        }

        /// Projects that the app builds by itself, without commands of theirs.
        enum Maker: String, Decodable, Sendable { case loader }

        /// Where a part lies on the running macOS.
        struct Place: Decodable, Hashable, Sendable {
            /// The new file first, then the restart with the new kernel.
            enum Update: String, Decodable, Sendable { case beforeKernel }

            /// The whole path, with the part's own name.
            let to: String
            /// "root:wheel". Nil: it doesn't matter.
            let owner: String?
            /// "755". Nil: as it was built.
            let mode: String?
            let update: Update?
        }

        let name: String
        /// Nil: it isn't published yet, and has to come from a folder on this Mac.
        let url: String?
        let commit: String?
        let tag: String?
        /// The names of the parts that it makes.
        let builds: [String]
        /// Projects whose parts have to be in PATH.
        let uses: [String]?
        /// Commands for bash, in this order, in the project's folder. Without them it can't be built yet.
        let steps: [String]?
        /// Where each part lies afterwards, below the project's folder.
        let products: [String: String]?
        /// Parts that don't go into the kernel collection, but onto the drive of the running macOS.
        var installs: [String: Place]? = nil
        /// In this order, on the release's own sources only.
        var patches: [Patch]? = nil
        var maker: Maker? = nil

        var id: String { name }
        var isPublished: Bool { url != nil && commit != nil }
        var canBeBuilt: Bool { maker != nil || steps?.isEmpty == false }
    }

    /// Recovery and the installer's second stage can have a kernel collection of their own. Then the installer sees no drive but its own, the installed macOS has the drivers for all others, and a driver that keeps macOS from starting leaves Recovery alone.
    enum KernelPart: String, Decodable, CaseIterable, Sendable { case recovery, everyday }

    struct AppleKexts: Decodable, Hashable, Sendable {
        let identifiers: [String]
        /// The project that needs them. Nil: always.
        let with: String?
        let status: TestStatus?
        /// Only for this one of two collections. A collection for all starts doesn't have them.
        var only: KernelPart? = nil
        var leaveOut: [LeftOut]? = nil

        /// A kext of Apple's that must not be in the same collection as one of our parts.
        struct LeftOut: Decodable, Hashable, Sendable {
            let identifier: String
            /// The part, not its project: that may have others.
            let with: String
            let why: String
        }
    }

    /// What the kernel is started with.
    struct BootArguments: Decodable, Hashable, Sendable {
        struct Argument: Decodable, Hashable, Sendable {
            let value: String
            /// False: it is only for people who look for faults. Then it counts only with its option.
            let needed: Bool
            /// macOS then lets something through that it stops on a Mac.
            var lowersProtection: Bool? = nil
            /// Nil: every start that this macOS has.
            var stages: [StartStage]? = nil
            /// Only if this part is built.
            var with: String? = nil
            /// "console=on": only with this value of an option.
            var option: String? = nil
        }

        let arguments: [Argument]
    }

    /// True if macOS itself can only be started with less protection than on a Mac. The user has to know before anything is written.
    /// What Recovery and the installer do without is over when macOS is there.
    var lowersProtection: Bool { bootArguments?.arguments.contains { $0.needed && $0.lowersProtection == true && $0.stages?.contains(.macOS) != false } ?? false }

    /// Those that are needed beside these projects. `part`: nil is the one collection for all starts.
    func appleKexts(for projects: [Project], in part: KernelPart? = nil) -> [String]? {
        guard let appleKexts else { return nil }
        let names = Set(projects.map(\.name))
        let groups = appleKexts.values.filter { $0.status != .planned && ($0.with.map(names.contains) ?? true) && ($0.only == nil || $0.only == part) }
        return Set(groups.flatMap(\.identifiers)).sorted()
    }

    /// All that is named, for whichever part.
    var leaveOut: [AppleKexts.LeftOut] { (appleKexts ?? [:]).values.filter { $0.status != .planned }.flatMap { $0.leaveOut ?? [] }.sorted { $0.identifier < $1.identifier } }

    /// Fetched from its maker when the image is made: the app doesn't bring it along.
    struct BoardFirmware: Decodable, Hashable, Sendable {
        struct File: Decodable, Hashable, Sendable {
            let path: String
            let sha256: String
        }

        /// The address before each path.
        let from: String
        let files: [File]
    }

    let version: String
    let build: String
    let minimumDriveBytes: Int64?
    /// Apple's kexts for the kernel collection, in groups. Without them none is made yet.
    let appleKexts: [String: AppleKexts]?
    var bootArguments: BootArguments?
    let requirements: [Requirement]
    let projects: [Project]
}

/// What a board has with one macOS: boards/<manufacturer>/<board>.json and the files that it stands on, added up by `ListsSum`.
nonisolated struct BoardFile: Decodable, Sendable {
    struct Component: Decodable, Hashable, Identifiable, Sendable {
        struct Firmware: Decodable, Hashable, Sendable {
            let path: String
            let files: [String]
            /// Where their maker offers them, and the licence that comes with them.
            var packages: [RadioFirmware.Package]? = nil
            var license: String? = nil
        }

        enum Needed: String, Decodable, Sendable { case always, recommended, option }

        let id: String
        let title: String
        let detail: String?
        let needed: Needed
        /// "graphics=on": the option and the value that ask for it.
        let option: String?
        let builds: [String]
        /// One part more, by the value of the option `chosenBy`.
        let oneOf: [String: String]?
        let chosenBy: String?
        let firmware: Firmware?
        /// What is less safe with it than on a Mac, in one sentence for the user.
        let lowersProtection: String?
        /// What the kernel has to be started with for it.
        var bootArguments: [String]? = nil
        /// It works without them, but less well.
        var advisedBootArguments: [String]? = nil
        /// Its kexts are only for this one of two collections. A collection for all starts has them, too.
        var only: MacOSFile.KernelPart? = nil
    }

    struct Option: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case toggle, choice, hex }

        struct Value: Decodable, Sendable {
            let value: String
            let title: String
            let detail: String?
            let status: TestStatus?
        }

        struct Conflict: Decodable, Sendable {
            let option: String
            let value: String
            let reason: String
        }

        let id: String
        let title: String
        let detail: String?
        let type: Kind
        let `default`: String
        let maxDigits: Int?
        let values: [Value]?
        let conflicts: [Conflict]?
        /// Of the whole option; without one it can be chosen.
        let status: TestStatus?
    }

    struct Missing: Decodable, Hashable, Identifiable, Sendable {
        let id: String
        let what: String
        /// True if no installer can be made without it.
        let blocks: Bool
    }

    let chip: String
    /// On which kind of it, in a sentence or two for the user.
    var tested: String? = nil
    let components: [Component]
    let options: [Option]
    let missing: [Missing]
    /// Files that the board's own firmware reads from the drive.
    var boardFirmware: MacOSFile.BoardFirmware? = nil
}

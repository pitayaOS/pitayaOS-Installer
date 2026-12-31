import Foundation

/// Everything that the user decided, fixed at the moment when the build starts. This is all that a build engine gets.
nonisolated struct BuildPlan: Hashable, Sendable {
    enum Destination: Hashable, Sendable {
        case drive(Drive)
        case images(ImageSettings)
    }

    struct Project: Hashable, Sendable {
        let project: MacOSFile.Project
        let source: ProjectSource
        /// Those of the project's parts that this board needs.
        let parts: [String]
    }

    struct Collection: Hashable, Sendable {
        let appleKexts: [String]
        /// The files of our kexts that are only for the other one.
        let without: Set<String>
    }

    /// In plain words, for people who don't know what a signature is.
    static let runsAnyProgramText = "macOS doesn’t check who made a program, or whether somebody changed it. Harmful programs that a Mac would stop can run."

    /// These the app says by itself, whatever the lists say: a list may add to them, but can't take them away.
    static let ownWarnings: [(isAbout: @Sendable (String) -> Bool, text: String)] = [
        ({ $0 == "PitayaSecrets" }, "You can turn on FileVault. But the board has no Secure Enclave, and the key lies on the drive as well, so nobody can promise that it protects your data as on a Mac."),
        ({ $0.hasSuffix("-macos.adt") }, "The kernel and the drivers are not signed by Apple, so most of macOS’s System Integrity Protection is off, although csrutil calls it enabled. Only the protected system folders are closed, once the setup is done."),
    ]

    let board: Board
    /// The value of every option of the board, also of those that the user did not touch.
    let options: OptionValues
    let components: [ComponentKind: Component]
    let projects: [Project]
    let destination: Destination
    /// For the macOS on the board.
    let firstSettings: FirstSettings
    /// Apple's kexts for the kernel collection. Nil: the lists don't know them yet, and none is made.
    let appleKexts: [String]?
    /// What goes into each of two collections. Nil: the lists have nothing that is for Recovery only, so there is one for all starts.
    let collections: [MacOSFile.KernelPart: Collection]?
    /// Kexts of Apple's that don't go together with parts of this plan. They must not come along either.
    let leftOut: [MacOSFile.AppleKexts.LeftOut]
    /// What the lists say that the kernel has to be started with, for this board and these options.
    private let arguments: [MacOSFile.BootArguments.Argument]
    let advisedBootArguments: [String]
    /// What the board's own firmware wants on the drive.
    let boardFirmware: MacOSFile.BoardFirmware?
    /// What is less safe than on a Mac, in sentences for the user. Empty: nothing.
    let weaknesses: [String]
    /// "0.1", or "0.1, changed" if anything else than the release's own commits is built, or for a macOS that it has no list for.
    let release: String
    /// Where the lists come from.
    let lists: Installation.Lists
    /// Another drive in the same Raspberry Pi with a system on it, which the board may start in place of the installer.
    let startsFirst: Drive.BoardKind?

    var erasesDrive: Bool { if case .drive = destination { true } else { false } }
    /// Where macOS keeps its settings. Boards without this option have a chip.
    var settingsPlace: SettingsPlace { options["nvram"]?.word == SettingsPlace.partition.rawValue ? .partition : .chip }
    /// Whether the lists have everything that an installer needs, or only the parts of a system.
    var isForInstaller: Bool { board.blocking.isEmpty && projects.contains { $0.project.maker == .loader } }

    /// In the order of the lists, first those of every start.
    func bootArguments(for stage: StartStage) -> [String] {
        (arguments.filter { $0.stages == nil } + arguments.filter { $0.stages?.contains(stage) == true }).map(\.value)
    }

    /// Parts for the drive of the running macOS: the file among the built parts, and its place there.
    var files: [(name: String, place: MacOSFile.Project.Place)] {
        projects.flatMap { item in
            item.parts.compactMap { part in
                guard let place = item.project.installs?[part], let product = item.project.products?[part] else { return nil }
                return ((product as NSString).lastPathComponent, place)
            }
        }.sorted { $0.place.to < $1.place.to }
    }

    init(board: Board, values: OptionValues, components: [ComponentKind: Component], needs: BuildNeeds, sources: (MacOSFile.Project) -> ProjectSource,
         release: String, isListedMacOS: Bool, appleKexts: [String]? = nil, appleKextsOfParts: [MacOSFile.KernelPart: [String]] = [:], leaveOut: [MacOSFile.AppleKexts.LeftOut] = [], bootArguments: MacOSFile.BootArguments? = nil, boardFirmware: MacOSFile.BoardFirmware? = nil, runsAnyProgram: Bool, firstSettings: FirstSettings = FirstSettings(), lists: Installation.Lists = .init(from: "app"), destination: Destination, startsFirst: Drive.BoardKind? = nil) {
        self.lists = lists
        self.startsFirst = startsFirst
        let parts = board.parts(with: values)
        self.board = board
        self.options = Dictionary(uniqueKeysWithValues: board.options.map { ($0.id, $0.value(in: values, of: board)) })
        self.components = components.filter { needs.kinds.contains($0.key) }
        self.projects = needs.projects.map { Project(project: $0, source: sources($0), parts: $0.builds.filter(parts.contains)) }
        self.destination = destination
        self.firstSettings = firstSettings
        let used = board.components(with: values), leftOut = leaveOut.filter { parts.contains($0.with) }
        self.leftOut = leftOut
        self.appleKexts = appleKexts?.filter { name in !leftOut.contains { $0.identifier == name } }
        /// The files of these parts, but not of one that another component wants everywhere.
        func files(only part: MacOSFile.KernelPart) -> Set<String> {
            let names = Set(used.filter { $0.only == part }.flatMap(\.builds)).subtracting(used.filter { $0.only != part }.flatMap(\.builds))
            return Set(needs.projects.flatMap { project in project.builds.filter(names.contains).compactMap { project.products?[$0] } }.map { ($0 as NSString).lastPathComponent })
        }
        if let recovery = appleKextsOfParts[.recovery], let everyday = appleKextsOfParts[.everyday], !files(only: .recovery).isEmpty {
            func kexts(_ all: [String]) -> [String] { all.filter { name in !leftOut.contains { $0.identifier == name } } }
            self.collections = [.recovery: Collection(appleKexts: kexts(recovery), without: files(only: .everyday)), .everyday: Collection(appleKexts: kexts(everyday), without: files(only: .recovery))]
        } else {
            self.collections = nil
        }
        // Those of a component are for a driver of the running macOS
        self.arguments = (bootArguments?.arguments ?? []).filter { argument in
            (argument.needed || argument.option != nil) && argument.with.map(parts.contains) ?? true && argument.option.map { board.isChosen($0, in: values) } ?? true
        } + used.flatMap { $0.bootArguments ?? [] }.map { .init(value: $0, needed: true, stages: [.macOS]) }
        self.advisedBootArguments = used.flatMap { $0.advisedBootArguments ?? [] }
        self.boardFirmware = boardFirmware
        let own = Self.ownWarnings.filter { warning in parts.contains(where: warning.isAbout) }.map(\.text)
        self.weaknesses = (runsAnyProgram ? [Self.runsAnyProgramText] : []) + own + used.compactMap(\.lowersProtection).filter { !own.contains($0) }
        self.release = isListedMacOS && projects.allSatisfy { $0.source == .release } ? release : release + ", changed"
    }
}

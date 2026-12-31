import AppKit
import Foundation
import Observation

nonisolated enum InstallerStep: String, CaseIterable, Sendable {
    /// The options come before the components: what the Mac needs for the build depends on them.
    case welcome, board, macOS, options, components, destination, imageSettings, summary, building, finished
}

@Observable
final class InstallerModel {
    enum DestinationChoice: Hashable {
        case drive(Drive.ID)
        case images
    }

    enum Outcome: Equatable {
        case done
        case failed(String, log: URL?)
    }

    private(set) var step = InstallerStep.welcome
    /// From the Help menu and the pages, over whatever page there is.
    enum HelpSheet: String, Identifiable { case notice, feedback; var id: Self { self } }
    var helpSheet: HelpSheet?
    /// For which version of the app its user has read what it is.
    private var noticeVersion: String?

    // The lists
    private(set) var distribution: Distribution?
    private(set) var distributionProblem: String?
    /// A folder of the user's with the lists, in place of those that the app brings along.
    private(set) var listsFolder: URL?
    /// While GitHub is asked, nobody can go on: the lists must not change under what was chosen already.
    private(set) var isAskingForLists = false
    /// Those from GitHub, once they are there.
    private(set) var published: Distribution?
    /// Only what differs from the lists.
    private(set) var sources: [String: ProjectSource] = [:]
    private let defaults: UserDefaults?

    // Board
    var boardID: Board.ID?
    var optionValues: OptionValues = [:]
    /// For the macOS on the board, as it was typed.
    var firstSettings = FirstSettings()
    var offersWiFi = FirstSettings.offersWiFi
    /// Without the radio's driver there is no network to join.
    var hasWiFi: Bool { offersWiFi && board?.parts(with: optionValues).contains("InfineonCYW43455") == true }
    /// What of it can be used with these options.
    var usedSettings: FirstSettings { hasWiFi ? firstSettings : firstSettings.withoutWiFi }
    /// The network's key goes only onto a drive that the app writes itself. An image is a file that people keep, copy and give away.
    var leavesOutWiFi: Bool { destination == .images && !usedSettings.wifiName.isEmpty }
    var boards: [Board] { distribution?.boards ?? [] }
    /// Its parts and options depend on the macOS.
    var board: Board? { distribution?.board(boardID, with: (list ?? distribution?.list(for: nil, on: shownBoard))?.list.build).flatMap { $0.isAvailable ? $0 : nil } }
    private var shownBoard: Board? { boards.first { $0.id == boardID } }

    // macOS
    /// Which macOS the installer installs. Nil as long as nobody was asked: with only one there is no question.
    private(set) var macOSBuild: String?
    /// Those that the lists have for the board, the oldest first.
    var systems: [MacOSFile] { (distribution?.macOS ?? []).filter { shownBoard?.builds.contains($0.build) == true }.reversed() }
    var system: MacOSFile? { systems.first { $0.build == macOSBuild } }
    var macVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    /// Why this macOS can't be chosen on this Mac, in two short lines.
    func problem(of system: MacOSFile) -> [String]? {
        // Apple packs macOS 27 in a way that no older macOS can unpack: ReplacementPatch
        guard let needed = Int(system.version.majorVersion), needed >= 27, macVersion < 27 else { return nil }
        return ["Needs macOS 27", "on this Mac"]
    }
    func status(of system: MacOSFile) -> TestStatus? { distribution?.board(boardID, with: system.build)?.status }
    func isAvailable(_ system: MacOSFile) -> Bool { problem(of: system) == nil && distribution?.board(boardID, with: system.build)?.isAvailable == true }

    func select(_ system: MacOSFile) {
        guard isAvailable(system), system.build != macOSBuild else { return }
        let before = board
        macOSBuild = system.build
        // The installer and the kit of the other macOS are of no use now
        chosenByHand.subtract([.macOS, .kernelDebugKit])
        accept(found.values.flatMap(\.self) + others, asBefore: before)
    }

    /// The versions that are asked for on the page of the components.
    var majors: Set<String> { system.map { [$0.version.majorVersion] } ?? Set((distribution?.macOS ?? []).map(\.version.majorVersion)) }

    // Components
    private(set) var found: [ComponentKind: [Component]] = [:]
    private(set) var hasSearched = false
    private(set) var selectedComponents: [ComponentKind: Component] = [:]
    private var chosenByHand: Set<ComponentKind> = []
    private var addedByHand: [Component] = []
    /// What was found for another macOS than the selected one.
    private var others: [Component] = []
    /// The disks with the selected components: erasing one of them would take away what the build needs.
    private var componentDisks: Set<String> = []

    // Destination
    let monitor = DriveMonitor()
    /// A Raspberry Pi on a cable, which can offer its own drives.
    let pi: PiConnection
    /// With a Raspberry Pi connected only its drives are offered, unless the user wants to see all.
    var showsAllDrives = false
    var offersPiDrives: Bool { pi.state == .offering && !showsAllDrives }
    /// With another question on the page, an answer that can't be seen there must not count.
    func offerChanged() { if offersPiDrives, destination != nil, selectedDrive?.isInBoard != true, step == .destination { destination = nil } }
    var offeredDrives: [Drive] { offersPiDrives ? monitor.drives.filter(\.isInBoard) : monitor.drives }
    var destination: DestinationChoice?
    var images = ImageSettings()

    // Build
    let engine: any BuildEngine
    private(set) var plan: BuildPlan?
    private(set) var progress = BuildProgress(stage: "", fraction: 0)
    private(set) var outcome: Outcome?
    /// Whether something was written to the chosen drive.
    private(set) var hasTouchedDrive = false
    /// Whether the user didn't want to wait until the drive was read back.
    private(set) var wasNotVerified = false
    private var build: Task<Void, Never>?

    /// `defaults`: where the choice of the lists and versions is kept; nil keeps nothing.
    init(engine: any BuildEngine, lists: URL = Distribution.bundled, defaults: UserDefaults? = nil, pi: PiConnection = PiConnection()) {
        self.pi = pi
        self.engine = engine
        self.defaults = defaults
        if let data = defaults?.data(forKey: "ProjectSources") { sources = (try? JSONDecoder().decode([String: ProjectSource].self, from: data)) ?? [:] }
        noticeVersion = defaults?.string(forKey: "NoticeRead")
        listsFolder = defaults?.string(forKey: "ListsFolder").map { URL(filePath: $0) }
        load(from: listsFolder ?? lists)
    }

    // MARK: The lists

    private func load(from folder: URL) {
        do {
            distribution = try Distribution.load(from: folder)
            if let listsFolder { distribution?.origin = .folder(listsFolder) }
            distributionProblem = nil
        } catch {
            distribution = nil
            distributionProblem = error.localizedDescription
        }
    }

    /// Takes the lists from this folder, or with nil from the app.
    func useLists(in folder: URL?) {
        listsFolder = folder
        defaults?.set(folder?.path, forKey: "ListsFolder")
        load(from: folder ?? Distribution.bundled)
        // Only the first page says what is wrong with lists
        if distribution == nil { step = .welcome } else if board == nil, step != .welcome { step = .board }
        updateComponentDisks()
    }

    /// What the lists from GitHub have changed since this app was made. Empty for others: whoever chose a folder knows it.
    var listsChanges: [(String, String)] {
        guard let distribution, distribution.origin.published != nil, let boardID, let build = list?.list.build else { return [] }
        return ListsChange.rows(from: ListsSum(Distribution.bundled), to: distribution.sum, board: boardID, build: build)
    }

    /// Takes those from GitHub again, after others.
    func usePublishedLists() {
        guard let published else { return }
        useLists(in: nil)
        (distribution, distributionProblem) = (published, nil)
        updateComponentDisks()
    }

    /// Takes the newest signed lists from GitHub, or the last ones from there, whole or not at all. Without them the app's own copy stays, with the reason.
    /// Only on the first page, and never in place of a folder that the user chose.
    func askForLists(_ lists: PublishedLists = PublishedLists(kept: .standard)) async {
        guard listsFolder == nil, step == .welcome, !isAskingForLists else { return }
        isAskingForLists = true
        defer { isAskingForLists = false }
        var newest: Distribution?, reason: String?
        do { newest = try await lists.newest() } catch { reason = error.localizedDescription }
        guard listsFolder == nil, step == .welcome, !Task.isCancelled else { return }
        if let newest {
            published = newest
            usePublishedLists()
        } else {
            distribution?.origin = .app(reason: reason)
        }
    }

    func source(of project: MacOSFile.Project) -> ProjectSource {
        sources[project.name] ?? distribution?.localFolders[project.name].map { .folder($0.path) } ?? .release
    }

    /// Projects that the lists don't say how to build. What is built already needs no words.
    var unbuildable: [String] { needs.unbuildable.filter { name in !needs.projects.contains { $0.name == name && source(of: $0).isBuilt } } }

    /// Projects that nobody can download yet, and for which no folder is chosen.
    var unpublished: [String] { needs.projects.filter { !source(of: $0).has($0) }.map(\.name) }

    func setSource(_ source: ProjectSource?, of project: String) {
        sources[project] = source
        defaults?.set(try? JSONEncoder().encode(sources), forKey: "ProjectSources")
        updateComponentDisks()
    }

    /// The list for the selected macOS.
    var list: (list: MacOSFile, isExact: Bool)? {
        guard let system else { return distribution?.list(for: selectedComponents[.macOS], on: shownBoard) }
        guard let chosen = selectedComponents[.macOS], chosen.build != system.build else { return (system, true) }
        return chosen.isOne(of: majors) ? (system, false) : nil
    }

    var needs: BuildNeeds {
        // Without a list for the chosen macOS the page still has to say what is needed: another macOS is chosen there
        guard let list = list?.list ?? distribution?.list(for: nil, on: shownBoard)?.list, let board = board ?? distribution?.board(boardID, with: list.build), board.isAvailable else { return BuildNeeds() }
        return BuildNeeds(list: list, board: board, values: optionValues)
    }

    // MARK: Components

    func findComponents() async {
        let needs = needs
        guard !needs.kinds.isEmpty else { return }
        accept(await ComponentFinder.findAll(needs))
    }

    /// Takes the result of a search. What the user chose stays, as long as it is there; everything else follows the search.
    func accept(_ components: [Component]) { accept(components, asBefore: board) }

    private func accept(_ components: [Component], asBefore before: Board?) {
        defer { forgetOptions(of: before) }
        others = system == nil ? [] : components.filter { !$0.isOne(of: majors) }
        let components = system == nil ? components : components.filter { $0.isOne(of: majors) }
        addedByHand.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
        for kind in ComponentKind.allCases {
            let searched = components.filter { $0.kind == kind }
            let all = searched + addedByHand.filter { added in added.kind == kind && !searched.contains { $0.url == added.url } }
            found[kind] = all
            let chosen = chosenByHand.contains(kind) ? all.first { $0.url == selectedComponents[kind]?.url } : nil
            if chosen == nil { chosenByHand.remove(kind) }
            selectedComponents[kind] = chosen ?? best(of: all)
        }
        matchKit()
        hasSearched = true
        updateComponentDisks()
    }

    /// One that there is a list for, else the newest that is supported, else the newest. The finder sorts them.
    private func best(of components: [Component]) -> Component? {
        let listed = system.map { [$0.build] } ?? shownBoard?.builds ?? Set(distribution?.macOS.map(\.build) ?? [])
        return components.first { $0.kind == .macOS && listed.contains($0.build ?? "") } ?? components.first { $0.isOne(of: majors) } ?? components.first
    }

    /// Selects the Kernel Debug Kit for the selected macOS, unless the user chose one. Where several could be right, the one closest to it.
    private func matchKit() {
        guard !chosenByHand.contains(.kernelDebugKit), let macOS = selectedComponents[.macOS],
              let kit = found[.kernelDebugKit]?.last(where: { $0.matches(macOS) }) else { return }
        selectedComponents[.kernelDebugKit] = kit
    }

    /// Selects a file that the user chose. False if it is something else.
    func choose(_ url: URL, as kind: ComponentKind) async -> Bool {
        guard let component = await ComponentFinder.identify(url, as: kind, needs) else { return false }
        if found[kind]?.contains(where: { $0.url == component.url }) != true {
            found[kind, default: []].append(component)
            addedByHand.append(component)
        }
        select(component)
        return true
    }

    /// Turns off what needs files that the user doesn't have. The options page shows it.
    func continueWithoutFirmware() {
        for component in board?.components ?? [] where component.firmware != nil {
            guard let option = component.option?.split(separator: "=").first.map(String.init), case .toggle = board?.options.first(where: { $0.id == option })?.kind else { continue }
            optionValues[option] = .toggle(false)
        }
    }

    /// What was chosen for one macOS doesn't go over to an option that starts from another value with the next one: nobody has decided that.
    private func forgetOptions(of before: Board?) {
        guard let before, let now = board, before.id == now.id, before.options != now.options else { return }
        for option in before.options { if let next = now.options.first(where: { $0.id == option.id }), next.kind != option.kind { optionValues[option.id] = nil } }
    }

    func select(_ component: Component) {
        let before = board
        defer { forgetOptions(of: before) }
        chosenByHand.insert(component.kind)
        selectedComponents[component.kind] = component
        if component.kind == .macOS { matchKit() }
        updateComponentDisks()
    }

    var componentWarning: String? {
        guard let macOS = selectedComponents[.macOS] else { return nil }
        if let system, !macOS.isOne(of: majors) { return "\(macOS.title) isn’t the macOS that you selected. Choose an installer of macOS \(system.version)." }
        if !macOS.isOne(of: majors), list?.isExact != true { return "pitayaOS can be built for macOS \(majors.sorted().formatted(.list(type: .or))), not for \(macOS.title)." }
        if let kit = selectedComponents[.kernelDebugKit], !kit.matches(macOS) { return "\(kit.title) isn’t for the build of the selected macOS. Its drivers may not load." }
        if list == nil, let shownBoard { return "\(shownBoard.name) doesn’t go with \(macOS.title) yet. Choose another macOS." }
        if let list, !list.isExact { return "pitayaOS isn’t made for \(macOS.title) yet. The versions for macOS \(list.list.version) are used." }
        return nil
    }

    /// Whether the warning is about this component.
    func hasWarning(_ kind: ComponentKind) -> Bool {
        guard componentWarning != nil, let macOS = selectedComponents[.macOS] else { return false }
        let isKit = (macOS.isOne(of: majors) || list?.isExact == true) && selectedComponents[.kernelDebugKit].map { !$0.matches(macOS) } == true
        return kind == (isKit ? .kernelDebugKit : .macOS)
    }

    var missingComponents: [ComponentKind] { needs.kinds.filter { selectedComponents[$0] == nil } }
    private var hasComponents: Bool { list != nil && !needs.kinds.isEmpty && missingComponents.isEmpty }

    private func updateComponentDisks() {
        let folders = needs.projects.compactMap { project -> String? in
            switch source(of: project) {
            case .folder(let path), .built(let path): path
            case .release, .version: nil
            }
        }
        componentDisks = (selectedComponents.values.map(\.url.path) + folders).reduce(into: []) { $0.formUnion(DriveMonitor.wholeDisks(holding: $1)) }
    }

    // MARK: Destination

    var minimumDriveSize: Int64 { max(list?.list.minimumDriveBytes ?? 0, DriveLayout.smallestDrive) }

    var selectedDrive: Drive? {
        guard case .drive(let id) = destination else { return nil }
        return monitor.drives.first { $0.id == id && problem(of: $0) == nil }
    }

    /// Why a drive can't be selected.
    func problem(of drive: Drive) -> Drive.Problem? {
        drive.problem ?? (drive.isInBoard && pi.hasSeveral ? .severalBoards : nil) ?? (drive.size < minimumDriveSize ? .tooSmall : nil) ?? (drive.blockSize != DriveLayout.sector ? .sectors : nil) ?? (componentDisks.contains(drive.bsdName) ? .holdsComponent : nil)
    }

    /// To be called when the drives change: without the chosen one there is nothing to sum up.
    func drivesChanged() {
        if step == .building, !hasTouchedDrive, makesInstaller, case .drive(let drive) = plan?.destination, !monitor.drives.contains(where: { $0.id == drive.id }) {
            build?.cancel()
            build = nil
            return finish(.failed("“\(drive.name)” isn’t connected any more. Nothing was changed on it. Connect it again, then start anew.", log: nil))
        }
        guard case .drive = destination, selectedDrive == nil, step != .building, step != .finished else { return }
        destination = nil
        if step == .summary { step = .destination }
    }

    // MARK: Steps

    var canContinue: Bool {
        switch step {
        case .welcome: distribution != nil && !isAskingForLists
        case .board: board != nil
        case .macOS: system.map(isAvailable) ?? false
        case .options: board.map { board in board.options.allSatisfy { $0.problem(with: $0.value(in: optionValues, of: board)) == nil } } ?? false
        case .components: hasComponents
        case .destination: destination == .images || selectedDrive != nil
        case .imageSettings: images.problem(minimum: minimumDriveSize) == nil
        case .summary: makePlan() != nil && unbuildable.isEmpty && unpublished.isEmpty
        case .building, .finished: false
        }
    }

    /// Whether the user has to be told first that all of this is experimental: once for each version.
    var needsNotice: Bool { noticeVersion != Feedback.thisApp }
    func noticeWasRead() { noticeVersion = Feedback.thisApp; defaults?.set(noticeVersion, forKey: "NoticeRead") }

    /// The pages in their order. The settings of the images belong only to images.
    private var steps: [InstallerStep] {
        InstallerStep.allCases.filter { ($0 != .imageSettings || destination == .images) && ($0 != .macOS || systems.count > 1) }
    }

    func goForward() {
        guard canContinue, step != .summary, let index = steps.firstIndex(of: step) else { return }
        step = steps[index + 1]
    }

    func goBack() {
        guard step != .building, step != .finished, let index = steps.firstIndex(of: step), index > 0 else { return }
        step = steps[index - 1]
    }

    // MARK: Build

    /// True if the build ends with an installer, and not only with its parts.
    var makesInstaller: Bool {
        let plan = step == .building || step == .finished ? plan : makePlan()
        return plan.map(engine.makesInstaller) ?? false
    }

    func makePlan() -> BuildPlan? {
        guard let board, let distribution, let list, hasComponents else { return nil }
        let target: BuildPlan.Destination
        if destination == .images {
            guard images.problem(minimum: minimumDriveSize) == nil else { return nil }
            target = .images(images)
        } else {
            guard let selectedDrive else { return nil }
            target = .drive(selectedDrive)
        }
        return BuildPlan(board: board, values: optionValues, components: selectedComponents, needs: needs, sources: source,
                         release: distribution.release, isListedMacOS: list.isExact, appleKexts: list.list.appleKexts(for: needs.projects),
                         appleKextsOfParts: Dictionary(uniqueKeysWithValues: MacOSFile.KernelPart.allCases.compactMap { part in list.list.appleKexts(for: needs.projects, in: part).map { (part, $0) } }),
                         leaveOut: list.list.leaveOut, bootArguments: list.list.bootArguments, boardFirmware: board.boardFirmware,
                         runsAnyProgram: list.list.lowersProtection, firstSettings: leavesOutWiFi ? usedSettings.withoutWiFi : usedSettings, lists: distribution.origin.lists, destination: target, startsFirst: startsFirst(target))
    }

    /// What else in the Raspberry Pi has a system on it. Its own order asks the card first, and nobody would know why Recovery doesn't come.
    private func startsFirst(_ target: BuildPlan.Destination) -> Drive.BoardKind? {
        guard case .drive(let drive) = target, drive.isInBoard else { return nil }
        return monitor.drives.filter { $0.isInBoard && $0.inBoard != .ssd && $0.canStart }.compactMap(\.inBoard).min { $0 == .card && $1 != .card }
    }

    /// To be called right before the build. If a file has gone in the meantime, it shows the page where another can be chosen.
    func filesAreThere() -> Bool {
        if needs.kinds.contains(where: { kind in !(selectedComponents[kind].map { FileManager.default.fileExists(atPath: $0.url.path) } ?? false) }) {
            step = .components
            return false
        }
        if destination == .images, !images.folderExists {
            step = .imageSettings
            return false
        }
        return true
    }

    func startBuild() {
        guard step == .summary, let plan = makePlan() else { return }
        self.plan = plan
        progress = BuildProgress(stage: "Preparing", fraction: 0)
        outcome = nil
        (hasTouchedDrive, wasNotVerified) = (false, false)
        step = .building
        build = Task {
            // Also while the window is in the Dock, macOS neither slows the build down nor lets the Mac sleep
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Building pitayaOS")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // A build that was just cancelled may still be ending, in the same folders
            await Command.allEnded()
            do {
                try Task.checkCancellation()
                for try await progress in engine.build(plan) {
                    self.progress = progress
                    if progress.touchesDrive { hasTouchedDrive = true }
                    if progress.wasNotVerified { wasNotVerified = true }
                }
                try Task.checkCancellation()
                finish(.done)
            } catch {
                // After a cancel the summary is shown again, and there is nothing to report
                if !Task.isCancelled { finish(.failed(error.localizedDescription, log: (error as? ProjectBuilder.Failure)?.log)) }
            }
        }
    }

    func cancelBuild() {
        guard step == .building else { return }
        build?.cancel()
        build = nil
        // The old contents are gone, and the new ones aren't whole: nobody may think that nothing has happened
        if hasTouchedDrive { return finish(.failed("The build was stopped while the drive was being written.", log: nil)) }
        step = .summary
        drivesChanged()
    }

    /// What quitting now would mean.
    var quitWarning: String {
        guard makesInstaller, hasTouchedDrive, case .drive(let drive) = plan?.destination else { return "The parts that are already built are kept, so the next build takes less time." }
        return "The \(drive.nameInText) will be left incomplete. Don’t start your \(plan?.board.name ?? "board") from it until you’ve created the installer again."
    }

    /// From the page of a failed build.
    func returnToSummary() {
        guard step == .finished else { return }
        step = .summary
        drivesChanged()
    }

    private func finish(_ outcome: Outcome) {
        self.outcome = outcome
        step = .finished
        // Most people do something else meanwhile. The Dock's icon jumps once, and only if the app isn't in front
        NSApplication.shared.requestUserAttention(.informationalRequest)
    }

    #if DEBUG
    /// Opens the app at a page, to look at it: `-InstallerStep options`. The choices before it are made up; with `-InstallerDrive YES` a connected drive is chosen in place of images.
    func jump(to step: InstallerStep) async {
        boardID = boards.first(where: \.isAvailable)?.id
        if UserDefaults.standard.bool(forKey: "InstallerNoWireless") { optionValues["wireless"] = .toggle(false) }
        // A page for macOS as on a Mac with 26: -InstallerMac 26, and with one chosen: -InstallerMacOS 25G450
        if case let version = UserDefaults.standard.integer(forKey: "InstallerMac"), version > 0 { macVersion = version }
        if let system = systems.first(where: { $0.build == UserDefaults.standard.string(forKey: "InstallerMacOS") }) { select(system) }
        if macOSBuild == nil, step != .board, step != .macOS, systems.count > 1, let first = systems.first(where: isAvailable) { select(first) }
        await findComponents()
        let drive = UserDefaults.standard.bool(forKey: "InstallerDrive") ? monitor.drives.first { problem(of: $0) == nil } : nil
        destination = drive.map { .drive($0.id) } ?? .images
        self.step = step == .building || step == .finished ? .summary : step
        if step == .building || step == .finished { startBuild() }
    }
    #endif
}

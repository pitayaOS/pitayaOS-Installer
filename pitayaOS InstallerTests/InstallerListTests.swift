import Foundation
import Testing
@testable import pitayaOS_Installer

/// The list that the app brings along, from distribution-pitayaOS.
@MainActor struct InstallerListTests {
    private let distribution = try! Distribution.load(from: Distribution.bundled)
    private var list: MacOSFile { distribution.macOS.first { $0.build == "25G450" }! }
    private var board: Board { distribution.board("pi5", with: "25G450")! }

    @Test func theVersionIsThere() {
        #expect(distribution.macOS.map(\.build) == ["26C91", "25G450"] && distribution.boards.count == 5)
        #expect(board.isAvailable && board.blocking.isEmpty)
    }

    /// 27 has a driver of ours that 26 doesn't have, and Apple's two that its screen waits for, whatever is chosen.
    @Test func the27thHasWhatItWaitsFor() throws {
        let new = try #require(distribution.macOS.first { $0.build == "26C91" }), pi5 = try #require(distribution.board("pi5", with: "26C91")), off = Dictionary(uniqueKeysWithValues: ["usb", "video", "wireless", "card", "header"].map { ($0, OptionValue.toggle(false)) })
        for values in [[:], off] {
            let needs = BuildNeeds(list: new, board: pi5, values: values), apple = try #require(new.appleKexts(for: needs.projects))
            #expect(needs.unknownParts.isEmpty && Set(["com.apple.iokit.IOTimeSyncFamily", "com.apple.plugin.IOgPTPPlugin", "com.apple.security.Image4"]).isSubset(of: apple) && !apple.contains("com.apple.nke.asp_tcp"))
            #expect(pi5.parts(with: values).isSuperset(of: ["NoSealedRegisters", "RP1Ethernet", ShaderHelper.programName]) && board.parts(with: values).isDisjoint(with: ["NoSealedRegisters", ShaderHelper.programName]))
            let graphics = try #require(needs.projects.first { $0.builds.contains(ShaderHelper.programName) })
            #expect(graphics.products?[ShaderHelper.programName]?.hasSuffix("/\(ShaderHelper.programName)") == true && graphics.products?["BroadcomV3D71AheadJob"]?.hasSuffix("/\(ShaderHelper.launchdName)") == true)
        }
    }

    /// Every part has a project, and every published project can be built.
    @Test func nothingIsMissing() {
        let needs = BuildNeeds(list: list, board: board, values: [:]), parts = board.parts(with: [:])
        #expect(parts.isSubset(of: Set(needs.projects.flatMap(\.builds))))
        for project in needs.projects where project.isPublished { #expect(project.canBeBuilt, "\(project.name)") }
        #expect(needs.projects.contains { $0.maker == .loader } && needs.projects.contains { $0.name == "PitayaSetup" && $0.canBeBuilt })
        let quiet = BuildNeeds(list: list, board: board, values: ["wireless": .toggle(false)])
        #expect(list.appleKexts(for: quiet.projects)?.count == 128 && !quiet.kinds.contains(.radioFirmware))
        #expect(needs.kinds.contains(.radioFirmware) && needs.firmwareFiles.count == 4 && list.appleKexts(for: needs.projects)?.contains("com.apple.iokit.IO80211Family") == true)
        #expect(list.appleKexts(for: needs.projects)?.contains("com.apple.iokit.IOHIDEventDriver") == true)
        #expect(board.boardFirmware?.files.count == 5)
    }

    /// With what is only planned as well, so that its words are looked at before it is offered.
    private var fullBoard: Board {
        var board = board
        for index in board.options.indices { board.options[index].isAvailable = true }
        return board
    }

    /// As the user of the board would expect it, and whoever doesn't want them gets nothing of them.
    @Test func filmsAreOnByDefault() throws {
        let option = try #require(board.options.first { $0.id == "video" }), parts: Set = ["BroadcomBCM2712HEVC", "BroadcomBCM2712IOMMU", "HEVCHelper", "HEVCHelperJob"]
        #expect(option.isAvailable && option.value(in: [:], of: board) == .toggle(true) && board.options.allSatisfy(\.isAvailable))
        #expect(board.parts(with: [:]).isSuperset(of: parts) && board.parts(with: ["video": .toggle(false)]).isDisjoint(with: parts))
        // The helper from the same sources as its driver, and under the names that the app looks for
        let project = try #require(list.projects.first { $0.builds.contains("BroadcomBCM2712HEVC") })
        #expect(parts.isSubset(of: Set(project.builds)) && project.products?["HEVCHelper"]?.hasSuffix("/\(FilmHelper.programName)") == true && project.products?["HEVCHelperJob"]?.hasSuffix("/\(FilmHelper.launchdName)") == true)
    }

    private func plan(_ values: OptionValues = [:]) -> BuildPlan {
        let board = fullBoard
        return BuildPlan(board: board, values: values, components: [:], needs: BuildNeeds(list: list, board: board, values: values), sources: { _ in .release }, release: "0", isListedMacOS: true, bootArguments: list.bootArguments, runsAnyProgram: true, destination: .images(ImageSettings()))
    }

    private func words(_ arguments: StageArguments, _ stage: StartStage) -> Set<String> { Set(arguments.line(for: stage).split(separator: " ").map(String.init)) }

    /// macOS itself starts without any, as on a Mac, and so it checks programs. What Recovery and the installer do without is over when macOS is there.
    @Test func fewWords() {
        let quiet = StageArguments(plan().bootArguments), all = StageArguments(plan(["console": .toggle(true), "verbose": .toggle(true)]).bootArguments), unchecked: Set = ["amfi_get_out_of_my_way=1", "amfi_allow_any_signature=1"], calm: Set = ["-wdt-no-iokit", "wdt=-1"]
        #expect(words(quiet, .macOS).isEmpty && !list.lowersProtection && words(quiet, .firstStart) == unchecked && words(quiet, .recovery) == unchecked.union(calm) && words(quiet, .update) == unchecked.union(calm).union(["-restore", "rd=md0"]))
        let text: Set = ["debug=0xa", "serial=3", "-noprogress", "-v"]
        for stage in StartStage.allCases {
            #expect(words(all, stage).subtracting(words(quiet, stage)) == ([.recovery, .macOS].contains(stage) ? text.union(["serial_restart=1"]) : text))
            #expect(all.line(for: stage).split(separator: " ").count == words(all, stage).count, "none twice")
            // Whoever wants a serial cable keeps the logo on the monitor, and the other way round
            let cable = StageArguments(plan(["console": .toggle(true)]).bootArguments), screen = StageArguments(plan(["verbose": .toggle(true)]).bootArguments)
            #expect(words(cable, stage).isDisjoint(with: ["-v", "-noprogress", "debug=0xa"]) && words(cable, stage).contains("serial=3"))
            #expect(words(screen, stage).subtracting(words(quiet, stage)) == ["-v", "-noprogress", "debug=0xa"])
        }
    }

    /// A Raspberry Pi stopped at every start after its installation: with this word nobody puts the system libraries in. The list's kernel decides it by itself in every start; the one before it couldn't in one of them.
    @Test func installedMacOSFindsItsLibraries() {
        let ours = StageArguments(plan().bootArguments), any: (String) -> Bool = { _ in false }
        #expect(StartStage.allCases.allSatisfy { !ours.line(for: $0).contains("dyld_flags") } && ours.problem(kernel: any, findsTheLibraries: true, startsTheInstaller: true) == nil)
        // With the kernel before it the second stage hung without the word: its disk in memory has no shared cache
        #expect(ours.problem(kernel: any, findsTheLibraries: true)?.contains("second stage needs dyld_flags=0x9") == true)
        func second(_ word: String, _ starts: Bool) -> String? { StageArguments(common: "a=1", more: [.update: "-restore rd=md0 \(word)"]).problem(kernel: any, findsTheLibraries: true, startsTheInstaller: starts) }
        #expect(second("dyld_flags=0x9", false) == nil && second("dyld_flags=0x9", true) == nil && second("dyld_flags=0", false) != nil && second("dyld_flags=0", true) != nil)
        for wrong in ["dyld_flags=0x9", "dyld_flags=0"] {
            #expect(StageArguments(common: wrong, more: [:]).problem(kernel: any)?.contains("dyld_flags") == true)
            #expect(StageArguments(common: "a=1", more: [.macOS: wrong]).problem(kernel: any)?.contains("macOS has it") == true)
            #expect(StageArguments(common: "a=1", more: [.recovery: wrong]).problem(kernel: any, findsTheLibraries: true)?.contains("recovery would stop it") == true)
        }
    }

    /// The warning about programs that nobody checks is for macOS itself. With the check on it goes, and the others stay.
    @Test func onlyMacOSsOwnStartCounts() throws {
        func list(_ stages: String) throws -> MacOSFile.BootArguments { try JSONDecoder().decode(MacOSFile.BootArguments.self, from: Data(#"{"arguments": [{"value": "amfi_get_out_of_my_way=1", "needed": true, "lowersProtection": true\#(stages)}]}"#.utf8)) }
        var file = self.list
        for (stages, lowers) in [("", true), (#", "stages": ["macOS"]"#, true), (#", "stages": ["recovery", "update", "firstStart"]"#, false)] {
            file.bootArguments = try list(stages)
            #expect(file.lowersProtection == lowers, "\(stages)")
        }
        #expect(board.components(with: [:]).compactMap(\.lowersProtection).contains { $0.contains("FileVault") })
    }

    /// Two kernels with the opposite rule for a broken seal: one checks it unless it is told not to, the public one only if it is told to.
    @Test func argumentsHaveToFitTheKernel() {
        let old: (String) -> Bool = { ["-unsealed_root"].contains($0) }, new: (String) -> Bool = { ["root_seal", "trust_caches", "-bsdmgroot"].contains($0) }, other: (String) -> Bool = { _ in false }
        let ours = StageArguments(plan(["console": .toggle(true), "verbose": .toggle(true)]).bootArguments)
        // The list's kernel knows none of these words
        #expect(ours.problem(kernel: other) == nil && ours.problem(kernel: old)?.contains("-unsealed_root") == true)
        #expect(ours.problem(kernel: new)?.contains("trust_caches=1 for recovery") == true)
        func arguments(_ recovery: String, _ first: String, _ macOS: String) -> StageArguments { StageArguments(common: "a=1", more: [.recovery: recovery, .firstStart: first, .macOS: macOS]) }
        #expect(arguments("trust_caches=1", "trust_caches=1 -bsdmgroot root_seal=1", "trust_caches=1 -bsdmgroot root_seal=1").problem(kernel: new) == nil)
        #expect(arguments("trust_caches=1 root_seal=1", "trust_caches=1 -bsdmgroot", "trust_caches=1 -bsdmgroot").problem(kernel: new)?.contains("root_seal=1") == true)
        #expect(arguments("trust_caches=1", "trust_caches=1 -bsdmgroot-ramdisk", "trust_caches=1 -bsdmgroot").problem(kernel: new)?.contains("-bsdmgroot for firstStart") == true, "another word that begins like it is not enough")
        #expect(arguments("", "", "").problem(kernel: old)?.contains("-unsealed_root") == true)
        #expect(arguments("-unsealed_root", "", "-unsealed_root").problem(kernel: old)?.contains("macOS") == true)
    }

    @Test func unknownStageIsRefused() {
        #expect(throws: (any Error).self) { _ = try JSONDecoder().decode([StartStage].self, from: Data(#"["recovery", "reovery"]"#.utf8)) }
        #expect((try? JSONDecoder().decode([StartStage].self, from: Data(#"["recovery", "update", "firstStart", "macOS"]"#.utf8))) == StartStage.allCases)
    }

    /// With one collection for all starts the installer must not get the drivers for other drives.
    @Test func otherDrivesAreForEveryDayOnly() throws {
        let projects = BuildNeeds(list: list, board: board, values: [:]).projects, one = try #require(list.appleKexts(for: projects)), everyday = try #require(list.appleKexts(for: projects, in: .everyday))
        let more = Set(everyday).subtracting(one)
        #expect(list.appleKexts(for: projects, in: .recovery) == one && !one.contains(where: KernelCollection.isForOtherDrives) && more.count == 29 && more.contains("com.apple.iokit.IOUSBMassStorageDriver"))
        // This one would open the settings chip
        #expect(!everyday.contains("com.apple.driver.AppleDiagnosticDataAccessReadOnly") && !everyday.contains("com.apple.driver.AppleSmartBatteryManager") && !everyday.contains("com.apple.private.KextAudit"))
    }

    @Test func partsAreDividedBetweenTwoCollections() throws {
        func plan(_ only: String) throws -> BuildPlan {
            let text = #"{"chip": "s", "missing": [], "options": [], "components": [{"id": "a", "title": "A", "needed": "always", "builds": ["Both", "Shared"]}, {"id": "b", "title": "B", "needed": "always", "builds": ["Disk", "Shared"]\#(only)}, {"id": "c", "title": "C", "needed": "always", "only": "everyday", "builds": ["Setup"]}]}"#
            let file = try JSONDecoder().decode(BoardFile.self, from: Data(text.utf8)), entry = try JSONDecoder().decode(ReleaseFile.Board.self, from: Data(#"{"manufacturer": "m", "id": "pi5", "name": "B", "macOS": {"x": "tested"}}"#.utf8))
            let names = ["Both", "Shared", "Disk", "Setup"], project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: names, uses: nil, steps: ["true"], products: Dictionary(uniqueKeysWithValues: names.map { ($0, "build/\($0).kext") }))
            var needs = BuildNeeds(); needs.projects = [project]
            return BuildPlan(board: Board(entry: entry, file: file), values: [:], components: [:], needs: needs, sources: { _ in .release }, release: "0", isListedMacOS: true, appleKexts: ["a"], appleKextsOfParts: [.recovery: ["a"], .everyday: ["a", "b"]], runsAnyProgram: true, destination: .images(ImageSettings()))
        }
        let two = try #require(try plan(#", "only": "recovery""#).collections)
        #expect(two[.everyday]?.without == ["Disk.kext"] && two[.recovery]?.without == ["Setup.kext"] && two[.everyday]?.appleKexts == ["a", "b"] && two[.recovery]?.appleKexts == ["a"])
        // Without a driver that is for Recovery alone, one collection has to do for all starts
        #expect(try plan("").collections == nil && self.plan().collections == nil)
    }

    /// They have to be there after an installation. Which ones, only their project knows.
    @Test func commandsComeWithTheInstaller() {
        #expect(board.parts(with: [:]).isSuperset(of: ["Commands", "CommandSums"]) && plan().files.isEmpty)
        #expect(list.projects.first { $0.name == "PiUtilities" }?.products?["Commands"] == "build/install")
    }

    /// Nobody needs more than a board and a drive, and the driver for the partition comes with it alone.
    @Test func settingsPartitionHasItsDriver() throws {
        #expect(board.parts(with: [:]).contains("PitayaNOR") && plan().settingsPlace == .partition && plan(["nvram": .choice("partition")]).settingsPlace == .partition)
        #expect(!board.parts(with: ["nvram": .choice("w25q128")]).contains("PitayaNOR") && plan(["nvram": .choice("w25q128")]).settingsPlace == .chip)
        let component = try #require(board.components.first { $0.option == "nvram=partition" })
        #expect(component.builds == ["PitayaNOR"] && list.projects.contains { $0.name == "PitayaNOR" && $0.canBeBuilt })
    }

    /// macOS can erase what lies in the slot, so nobody gets that unasked, and Recovery and the installer never.
    @Test func cardSlotIsOffByDefault() throws {
        let option = try #require(board.options.first { $0.id == "card" }), name = "BroadcomBCM2712SDHCI"
        #expect(option.isAvailable && option.value(in: [:], of: board) == .toggle(false) && option.detail.contains("erase"))
        #expect(!board.parts(with: [:]).contains(name) && board.parts(with: ["card": .toggle(true)]).contains(name))
        #expect(board.components.first { $0.builds.contains(name) }?.only == .everyday)
        // The trees have the node only if somebody switches it on
        #expect(list.projects.first { $0.name == "DeviceTrees" }?.steps?.first?.contains("bcm2712-sdhci.dtsi") == true)
    }

    /// Recovery's disk is in memory, and only there. The jobs of the installed macOS have no place in Recovery.
    @Test func recoveryAndMacOSHaveTheirOwnDrivers() throws {
        let parts = board.parts(with: [:]), project = try #require(list.projects.first { $0.name == "PitayaMemoryDisk" })
        #expect(parts.isSuperset(of: ["PitayaMemoryDisk", "BroadcomBCM2712Watchdog"]) && !parts.contains("PiStorage"))
        #expect(project.commit != nil && project.url?.hasPrefix("https://github.com/pitayaOS/") == true)
        func only(_ part: MacOSFile.KernelPart) -> Set<String> { Set(board.components.filter { $0.only == part }.map(\.id)) }
        #expect(only(.recovery) == ["memoryDisk"] && only(.everyday) == ["setup", "sensors", "sound", "video", "card"])
    }

    /// Everything in the kernel is public, so there is nothing for the app to change in it.
    @Test func kernelIsThePublicOne() throws {
        let kernel = try #require(list.projects.first { $0.name == "xnu" })
        #expect(kernel.patches == nil && kernel.isPublished && list.projects.allSatisfy { $0.patches == nil })
    }

    /// What isn't published has to come from this Mac.
    @Test func unpublishedNeedsAFolder() throws {
        let project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: ["A"], uses: nil, steps: ["true"], products: ["A": "A.kext"])
        #expect(!ProjectSource.release.has(project) && !ProjectSource.version("main").has(project))
        #expect(ProjectSource.built("/x").has(project) && ProjectSource.folder("/x").has(project))
        #expect(ProjectSource.release.title(for: project) == "Not published yet")
    }

    @Test func builtPartsAreTakenAsTheyAre() async throws {
        let root = URL.temporaryDirectory.appending(path: "built-\(UUID().uuidString)"), ready = root.appending(path: "ready"); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: ready, withIntermediateDirectories: true)
        try Data("kext".utf8).write(to: ready.appending(path: "A.kext"))
        let project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: ["A", "B"], uses: nil, steps: nil, products: ["A": "build/A.kext", "B": "B.kext"])
        let work = WorkFolder(root: root.appending(path: "work")); try work.create()
        func builder(_ parts: [String], _ source: ProjectSource) -> ProjectBuilder { ProjectBuilder(item: .init(project: project, source: source, parts: parts), work: work, environment: [:]) }
        let good = builder(["A"], .built(ready.path))
        try await good.fetch(); try await good.build(); try good.collect()
        #expect(try Data(contentsOf: work.parts.appending(path: "A.kext")) == Data("kext".utf8))
        #expect(throws: ProjectBuilder.Failure.self) { try builder(["B"], .built(ready.path)).collect() }
        await #expect(throws: ProjectBuilder.Failure.self) { try await builder(["A"], .release).fetch() }
    }

    /// Drivers for two macOS can have one name. The second must not take the place of the first without a word.
    @Test func twoPartsOfOneNameStopTheBuild() async throws {
        let root = URL.temporaryDirectory.appending(path: "twice-\(UUID().uuidString)"); defer { try? FileManager.default.removeItem(at: root) }
        let work = WorkFolder(root: root.appending(path: "work")); try work.create()
        func item(_ project: String, _ text: String, _ product: String) throws -> BuildPlan.Project {
            let ready = root.appending(path: project); try FileManager.default.createDirectory(at: ready, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: ready.appending(path: (product as NSString).lastPathComponent))
            return .init(project: MacOSFile.Project(name: project, url: nil, commit: nil, tag: nil, builds: ["NVMe"], uses: nil, steps: nil, products: ["NVMe": product]), source: .built(ready.path), parts: ["NVMe"])
        }
        let old = try item("For26", "26", "build/NVMe.kext"), new = try item("For27", "27", "out/NVMe.kext"), other = try item("Other", "x", "NVMeStubs.kext")
        let twice = try #require(ProjectBuildEngine.madeTwice([old, other, new]))
        #expect(twice.file == "NVMe.kext" && twice.projects == ["For26", "For27"] && ProjectBuildEngine.madeTwice([old, other]) == nil)
        try ProjectBuilder(item: old, work: work, environment: [:]).collect()
        #expect(throws: ProjectBuilder.Failure.self) { try ProjectBuilder(item: new, work: work, environment: [:]).collect() }
        #expect(try Data(contentsOf: work.parts.appending(path: "NVMe.kext")) == Data("26".utf8))
        // In the lists that the app brings along no two are the same
        let distribution = try Distribution.load(from: Distribution.bundled)
        for list in distribution.macOS { #expect(ProjectBuildEngine.madeTwice(list.projects.map { .init(project: $0, source: .release, parts: $0.builds) }) == nil, "\(list.version)") }
    }

    /// Without paths or names of this Mac: the list may be shown to others.
    @Test func recordNamesNoFolder() throws {
        let project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: [], uses: nil, steps: nil, products: nil)
        var record = PartsRecord(release: "0.1", macOS: "26.7.5 (25G450)", driveBytes: 1, projects: [.init(project: project, source: .folder("/Users/somebody/P"), parts: []), .init(project: project, source: .built("/Users/somebody/Q"), parts: [])])
        record.add(Data("abc".utf8), as: "x")
        let text = String(decoding: try record.data, as: UTF8.self)
        #expect(!text.contains("somebody") && text.contains("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
    }
}

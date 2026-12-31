import AppKit
import Foundation
import SwiftUI
import Testing
@testable import pitayaOS_Installer

/// Lists that stay as they are, with things in them that a release may not have at the moment. The app's own have tests of their own.
enum OldLists {
    private final class Here {}
    static let folder = Bundle(for: Here.self).resourceURL!
    static let distribution = try! Distribution.load(from: folder)
}

private let distribution = OldLists.distribution
private let pi5 = distribution.boards.first { $0.id == "pi5" }!
private let list = distribution.macOS.first { $0.build == "25F71" }!

private func option(_ id: String, of board: Board = pi5) -> BoardOption { board.options.first { $0.id == id }! }

struct DistributionTests {
    /// The lists that the app brings along, and the old ones.
    private let both = [try! Distribution.load(from: Distribution.bundled), OldLists.distribution]

    @Test func listsFitTogether() {
        for distribution in both {
            #expect(Set(distribution.boards.map(\.id)).count == distribution.boards.count)
            #expect(distribution.boards.contains { $0.isAvailable })
            #expect(distribution.localFolders.isEmpty, "local.json must not be in the app")
        }
        for board in both.flatMap(\.boards) {
            for option in board.options {
                if case .choice(let choices, let value) = option.kind { #expect(choices.contains { $0.id == value && $0.isAvailable }, "\(board.name): \(option.id)") }
                for conflict in option.conflicts { #expect(board.options.contains { $0.id == conflict.option }, "\(board.name): \(option.id)") }
                #expect(!option.describe(option.defaultValue).isEmpty)
            }
        }
    }

    /// A row has one line for it, so that nothing jumps. 64 letters fit; what is behind them nobody reads.
    @Test func detailsFitIntoTheirRows() {
        for board in both.flatMap(\.boards) {
            for option in board.options {
                var texts = [option.detail]
                if case .choice(let choices, _) = option.kind { texts += choices.compactMap(\.detail) }
                for text in texts { #expect(text.count <= 64, "\(option.id): \(text)") }
            }
        }
    }

    /// Each part that is needed has a project, steps, and a place where it lies.
    @Test func everythingCanBeBuilt() {
        for distribution in both { for list in distribution.macOS {
            for board in distribution.boards.compactMap({ distribution.board($0.id, with: list.build) }) where board.isAvailable {
                let needs = BuildNeeds(list: list, board: board, values: [:])
                #expect(needs.unknownParts.isEmpty)
                #expect(needs.projects.allSatisfy { $0.canBeBuilt || !$0.isPublished })
                let products = Set(needs.projects.flatMap { $0.maker == .loader ? Set($0.builds) : Set(($0.products ?? [:]).keys) })
                #expect(board.parts(with: [:]).isSubset(of: products))
            }
        } }
    }

    @Test func untestedBoardsAreNotAvailable() {
        for board in both.flatMap(\.boards) where board.status == .untested { #expect(!board.isAvailable) }
    }

    @Test func needsFollowTheOptions() {
        let all = BuildNeeds(list: list, board: pi5, values: [:]), none = BuildNeeds(list: list, board: pi5, values: ["graphics": .toggle(false), "wireless": .toggle(false)])
        #expect(all.kinds.contains(.metalToolchain) && all.kinds.contains(.homebrewTools) && all.kinds.contains(.radioFirmware))
        #expect(!none.kinds.contains(.metalToolchain) && !none.kinds.contains(.homebrewTools) && !none.kinds.contains(.radioFirmware))
        #expect(!none.projects.contains { $0.name == "BroadcomV3D71" })
        #expect(none.kinds.contains(.xcode) && none.kinds.contains(.kernelDebugKit) && none.kinds.contains(.macOS))
    }

    @Test func appleKextsFollowTheProjects() throws {
        let all = try #require(list.appleKexts(for: BuildNeeds(list: list, board: pi5, values: [:]).projects))
        let some = try #require(list.appleKexts(for: BuildNeeds(list: list, board: pi5, values: ["wireless": .toggle(false)]).projects))
        #expect(all.contains("com.apple.iokit.IO80211Family") && !some.contains("com.apple.iokit.IO80211Family"))
        #expect(some.contains("com.apple.filesystems.apfs"))
        // Planned: it needs a driver that isn't there
        #expect(!all.contains("com.apple.driver.AppleVPKeyStore"))
    }

    @Test func usedProjectsComeFirst() throws {
        let names = BuildNeeds(list: list, board: pi5, values: [:]).projects.map(\.name)
        let tool = try #require(names.firstIndex(of: "adtc")), trees = try #require(names.firstIndex(of: "DeviceTrees"))
        #expect(tool < trees)
    }

    @Test func otherReleasesOfMacOS26UseTheClosestList() {
        func macOS(_ version: String, _ build: String) -> Component { Component(kind: .macOS, url: URL(filePath: "/x"), name: "", version: version, build: build, macOSVersion: version) }
        #expect(distribution.list(for: macOS("26.5", "25F71"))?.isExact == true)
        #expect(distribution.list(for: macOS("26.7.5", "25G450"))?.isExact == false)
        #expect(distribution.list(for: macOS("27.3.1", "26C91")) == nil)
    }

    // MARK: Lists with mistakes

    private func load(_ change: (inout [String: String]) -> Void) throws -> Distribution {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [String: String] = [:]
        for name in ["release.json", "25F71.json", "pi5.json", "common.json", "old.json"] { files[name] = try String(contentsOf: OldLists.folder.appending(path: name), encoding: .utf8) }
        change(&files)
        for (name, text) in files { try text.write(to: folder.appending(path: name), atomically: true, encoding: .utf8) }
        return try Distribution.load(from: folder)
    }

    @Test func mistakesAreFound() throws {
        _ = try load { _ in }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["pi5.json"] = nil } }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["release.json"] = "{" } }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["release.json"]!.replace("macOS/25F71.json", with: "../25F71.json") } }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["25F71.json"]!.replace("https://github.com/pitayaOS/xnu.git", with: "--upload-pack=touch /tmp/x") } }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["25F71.json"]!.replace("build/BroadcomV3D71.kext", with: "../../BroadcomV3D71.kext") } }
        #expect(throws: Distribution.Problem.self) { _ = try load { $0["pi5.json"]!.replace("NVMeStubs", with: "Unknown") } }
    }

    @Test(arguments: ["main", "0.1.0", "feature/x", "429be404"]) func goodVersion(_ text: String) { #expect(ProjectSource.isVersion(text)) }
    @Test(arguments: ["", "-f", "--upload-pack=x", "a b", "a..b", "$(x)", "a;b", "pull/1/head", "refs/pull/1/head"]) func badVersion(_ text: String) { #expect(!ProjectSource.isVersion(text)) }
}

struct BoardTests {
    @Test func swdNeedsTheDebugConnector() {
        var values: OptionValues = ["swd": .toggle(true), "console": .choice("debug")]
        #expect(option("swd").conflictReason(in: values, of: pi5) != nil)
        #expect(option("swd").value(in: values, of: pi5) == .toggle(false))
        values["console"] = .choice("header")
        #expect(option("swd").conflictReason(in: values, of: pi5) == nil)
        #expect(option("swd").value(in: values, of: pi5) == .toggle(true))
    }

    @Test func choiceThatIsNotThere() {
        #expect(option("console").value(in: ["console": .choice("nowhere")], of: pi5) == option("console").defaultValue)
        // Planned, so it can't be chosen
        #expect(option("nvram").value(in: ["nvram": .choice("partition")], of: pi5) == .choice("w25q128"))
    }

    @Test(arguments: ["", "0x1", "ABCDEF0123456789", "0Xabcdef0123456789"]) func goodECID(_ text: String) {
        #expect(option("ecid").problem(with: .text(text)) == nil)
    }

    @Test(arguments: ["0", "0x", "0x0000", "xyz", "12 34", "12345678901234567", "１２"]) func badECID(_ text: String) {
        #expect(option("ecid").problem(with: .text(text)) != nil)
    }
}

/// The part of the build that runs programs and copies files.
struct BuildTests {
    private func folder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func command(_ text: String, in folder: URL) -> Command {
        Command(arguments: ["/bin/bash", "-c", text], folder: folder, environment: ["PATH": "/usr/bin:/bin"], log: folder.appending(path: "log"))
    }

    @Test func commandWritesItsLog() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try await command("pwd; echo problem >&2; echo ${HOME:-none}", in: folder).run()
        let log = try String(contentsOf: folder.appending(path: "log"), encoding: .utf8)
        #expect(log.contains(folder.lastPathComponent) && log.contains("problem") && log.contains("none"))
        await #expect(throws: Command.Failure.self) { try await command("exit 3", in: folder).run() }
    }

    @Test func cancelEndsTheChildrenToo() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let start = Date()
        let task = Task { try await command("(sleep 2; touch late) & sleep 60; wait", in: folder).run() }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(Date().timeIntervalSince(start) < 2)
        try await Task.sleep(for: .seconds(2.2))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "late").path))
    }

    /// At any moment, also while it is just starting another one: that one can miss the signal.
    @Test func cancelLeavesNobodyBehind() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<100 {
            let task = Task { try await command("for i in 1 2 3 4 5 6 7 8 9; do (sleep 1.5; touch late) & done; wait", in: folder).run() }
            try await Task.sleep(for: .milliseconds(index % 20))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        try await Task.sleep(for: .seconds(2.2))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "late").path))
    }

    /// A project from a folder of the user's: changes come along, results of a build don't, and nothing is written there.
    @Test func localFolderStaysAsItIs() async throws {
        let base = try folder(); defer { try? FileManager.default.removeItem(at: base) }
        let own = base.appending(path: "own project"), work = WorkFolder(root: base.appending(path: "work"))
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try await command("git init -q '\(own.path)' && cd '\(own.path)' && echo out > .gitignore && mkdir out && echo old > out/old && echo 1 > a && echo 2 > b && git add a", in: base).run()
        let project = MacOSFile.Project(name: "P", url: "https://example.com/p.git", commit: "", tag: nil, builds: ["part"], uses: nil, steps: ["mkdir -p out && cat a b > out/part"], products: ["part": "out/part"])
        let builder = ProjectBuilder(item: .init(project: project, source: .folder(own.path), parts: ["part"]), work: work, environment: ["PATH": "/usr/bin:/bin"])
        func all() -> [String] { (FileManager.default.enumerator(atPath: own.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix(".git/") }.sorted() }
        let before = all()
        func part() async throws -> String {
            try? FileManager.default.removeItem(at: work.parts)   // as each build does
            try work.create(); try builder.prepareLog(); try await builder.fetch(); try await builder.build(); try builder.collect()
            return try String(contentsOf: work.parts.appending(path: "part"), encoding: .utf8)
        }
        let first = try await part()
        #expect(first == "1\n2\n")
        #expect(!FileManager.default.fileExists(atPath: work.source(of: "P").appending(path: "out/old").path))
        #expect(all() == before)
        // Changed and deleted files
        try "3\n".write(to: own.appending(path: "b"), atomically: true, encoding: .utf8)
        let second = try await part()
        #expect(second == "1\n3\n")
        try FileManager.default.removeItem(at: own.appending(path: "b"))
        await #expect(throws: ProjectBuilder.Failure.self) { _ = try await part() }
    }

    /// make builds what is newer than its result. A file that comes with an old date must be built all the same, and one that git still names must not come back.
    @Test func aNewVersionOfAFolderIsBuiltAnew() async throws {
        let base = try folder(); defer { try? FileManager.default.removeItem(at: base) }
        let own = base.appending(path: "own"), work = WorkFolder(root: base.appending(path: "work")), git = "git -C own -c user.name=t -c user.email=t@example.com"
        try await command("mkdir own && git init -q own && printf 'out/part: $(wildcard *.txt)\\n\\tmkdir -p out; cat *.txt > out/part\\n' > own/Makefile && echo out > own/.gitignore && echo 1 > own/a.txt && echo 2 > own/b.txt && \(git) add -A && \(git) commit -qm 1", in: base).run()
        let project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: ["part"], uses: nil, steps: ["make -s"], products: ["part": "out/part"])
        let builder = ProjectBuilder(item: .init(project: project, source: .folder(own.path), parts: ["part"]), work: work, environment: ["PATH": "/usr/bin:/bin"])
        func part() async throws -> String {
            try? FileManager.default.removeItem(at: work.parts)
            try work.create(); try builder.prepareLog(); try await builder.fetch(); try await builder.build(); try builder.collect()
            return try String(contentsOf: work.parts.appending(path: "part"), encoding: .utf8)
        }
        #expect(try await part() == "1\n2\n")
        // macOS's make counts whole seconds
        try await Task.sleep(for: .seconds(1.1))
        // Not committed, with a date long ago
        try await command("echo 3 > own/a.txt && touch -t 202001010000 own/a.txt", in: base).run()
        #expect(try await part() == "3\n2\n")
        // Another commit, again with old dates
        try await command("echo 4 > own/a.txt && \(git) commit -qam 2 && touch -t 202001010000 own/a.txt own/b.txt", in: base).run()
        #expect(try await part() == "4\n2\n")
        // Deleted, and git doesn't know it yet
        try await command("rm own/b.txt && rm -rf work/Sources/P/out && echo 5 > own/a.txt", in: base).run()
        #expect(try await part() == "5\n")
    }

    /// Folders inside of another repository, one that git leaves out there and one that it knows, and a repository without files: nobody should wonder later why the project is empty.
    @Test(arguments: [("own/out/copy", "only a part"), ("own/part", "only a part"), ("empty", "no files"), ("none", "isn’t a git repository")]) func folderHasToBeTheProjects(place: String, says: String) async throws {
        let base = try folder(); defer { try? FileManager.default.removeItem(at: base) }
        let work = WorkFolder(root: base.appending(path: "work")), project = MacOSFile.Project(name: "P", url: nil, commit: nil, tag: nil, builds: [], uses: nil, steps: ["true"], products: [:])
        try await command("mkdir -p own/out/copy own/part none && git init -q own && git init -q empty && echo out > own/.gitignore && touch own/out/copy/a own/part/a none/a", in: base).run()
        let builder = ProjectBuilder(item: .init(project: project, source: .folder(base.appending(path: place).path), parts: []), work: work, environment: ["PATH": "/usr/bin:/bin"])
        try work.create(); try builder.prepareLog()
        do { try await builder.fetch(); Issue.record("it was taken") } catch { #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)") }
    }

    /// A project that was published anew, with a history that has nothing in common with the old one. Results of the old version go, those of the same one stay.
    @Test func newHistoryStartsAnew() async throws {
        let base = try folder(); defer { try? FileManager.default.removeItem(at: base) }
        let origin = base.appending(path: "origin"), work = WorkFolder(root: base.appending(path: "work")), source = work.source(of: "P")
        func publish(_ text: String) async throws -> String {
            try await command("rm -rf '\(origin.path)' && git init -q -b main '\(origin.path)' && cd '\(origin.path)' && echo out > .gitignore && echo \(text) > a && git add . && git -c user.name=T -c user.email=t@example.com commit -qm \(text)", in: base).run()
            let commit = try #require(Tool.run("/usr/bin/git", ["-C", origin.path, "rev-parse", "HEAD"]))
            return String(decoding: commit, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        func fetch(_ commit: String) async throws {
            let project = MacOSFile.Project(name: "P", url: origin.path, commit: commit, tag: nil, builds: [], uses: nil, steps: ["true"], products: [:])
            let builder = ProjectBuilder(item: .init(project: project, source: .release, parts: []), work: work, environment: ["PATH": "/usr/bin:/bin"])
            try work.create(); try builder.prepareLog(); try await builder.fetch()
        }
        func result() -> Bool { FileManager.default.fileExists(atPath: source.appending(path: "out/nested/result").path) }
        let old = try await publish("old")
        try await fetch(old)
        // A project may fetch others while it is built
        try await command("mkdir -p out/nested && git init -q out/nested && echo old > out/nested/result", in: source).run()
        try await fetch(old)
        #expect(result())
        let new = try await publish("new")
        try await fetch(new)
        #expect(!result())
        #expect(try String(contentsOf: source.appending(path: "a"), encoding: .utf8) == "new\n")

        // A commit that the repository gives out, but that is neither on its main branch nor has a tag: on GitHub it could be a stranger's
        try await command("git checkout -q -b other && echo stranger > a && git -c user.name=S -c user.email=s@example.com commit -qam stranger && git config uploadpack.allowAnySHA1InWant true", in: origin).run()
        let stranger = String(decoding: try #require(Tool.run("/usr/bin/git", ["-C", origin.path, "rev-parse", "HEAD"])), as: UTF8.self).trimmingCharacters(in: .newlines)
        do { try await fetch(stranger); Issue.record("it was taken") } catch { #expect(error.localizedDescription.contains("isn’t one of ours"), "\(error.localizedDescription)") }
        #expect(try String(contentsOf: source.appending(path: "a"), encoding: .utf8) == "new\n", "nothing of it may be there")
        // With a tag it is ours, and an older one on main as well
        try await command("git tag 0.2", in: origin).run()
        try await fetch(stranger)
        #expect(try String(contentsOf: source.appending(path: "a"), encoding: .utf8) == "stranger\n")
        try await command("git checkout -q main && echo newer > a && git -c user.name=T -c user.email=t@example.com commit -qam newer", in: origin).run()
        try await fetch(new)
        #expect(try String(contentsOf: source.appending(path: "a"), encoding: .utf8) == "new\n")
    }
}

struct DriveTests {
    private let external = Drive.Description(isWhole: true, isInternal: false, bus: "USB", content: "GUID_partition_scheme")

    @Test func onlyExternalDrivesAreOffered() {
        #expect(Drive.isOffered(external))
        func isOffered(_ change: (inout Drive.Description) -> Void) -> Bool { var disk = external; change(&disk); return Drive.isOffered(disk) }
        #expect(!isOffered { $0.isInternal = true })
        #expect(!isOffered { $0.isInternal = true; $0.bus = "Apple Fabric" })
        #expect(!isOffered { $0.isInternal = true; $0.bus = "Secure Digital" })
        #expect(!isOffered { $0.isInternal = nil })
        #expect(!isOffered { $0.isWhole = false })
        #expect(!isOffered { $0.isWhole = nil })
        #expect(!isOffered { $0.bus = "Virtual Interface" })
        #expect(!isOffered { $0.content = "EF57347C-0000-11AA-AA11-00306543ECAC" })
    }

    /// On the Mac that runs the tests.
    @Test @MainActor func thisMacsOwnDiskIsNotOffered() async throws {
        let monitor = DriveMonitor(), own = DriveMonitor.wholeDisks(holding: "/")
        #expect(!own.isEmpty)
        monitor.start()
        try await Task.sleep(for: .seconds(1))
        #expect(monitor.drives.allSatisfy { !own.contains($0.bsdName) || $0.problem != nil })
        // The monitor must outlive its callbacks
        _ = Unmanaged.passRetained(monitor)
    }

    @Test func problems() {
        #expect(Drive.problem(isWritable: true, isStartupDisk: false) == nil)
        #expect(Drive.problem(isWritable: false, isStartupDisk: false) == .readOnly)
        #expect(Drive.problem(isWritable: true, isStartupDisk: true) == .startupDisk)
    }

    /// A Raspberry Pi on a Mac's port offers all that is in it. Only its NVMe drive can become an installer: a card and a stick look the same otherwise.
    @Test func drivesInABoard() {
        func problem(_ maker: String?) -> Drive.Problem? { Drive.problem(isWritable: true, isStartupDisk: false, inBoard: maker.map(Drive.BoardKind.init(maker:))) }
        #expect(problem(nil) == nil && problem("nvme0n1") == nil && problem("mmcblk0") == .notNVMe && problem("sda") == .notNVMe && problem("") == .notNVMe)
        #expect(["nvme0n1", "mmcblk0", "sda"].map { Drive.BoardKind(maker: $0).name } == ["SSD in Your Raspberry Pi", "SD Card in Your Pi", "USB Drive in Your Pi"])
    }

    /// The most common case: the drive that the board has started from every day. Nothing of it can be opened on a Mac, so the app has to say what it is.
    @Test func anotherSystemOnTheDrive() {
        func drive(_ volumes: [String], linux: Bool = true, unknown: Bool = false, macOS: [String] = []) -> Drive {
            Drive(id: 1, bsdName: "disk29", name: Drive.BoardKind.ssd.name, size: 2_000_398_934_016, blockSize: 512, problem: nil, icon: nil, volumes: volumes, hasLinux: linux, hasUnknown: unknown, macOS: macOS, inBoard: .ssd)
        }
        func question(_ drive: Drive) -> (title: String, text: String, button: String)? {
            BuildPlan(board: pi5, values: [:], components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: true, destination: .drive(drive)).systemQuestion
        }
        for (volumes, system) in [(["bootfs"], "Raspberry Pi OS"), (["boot"], "Raspberry Pi OS"), (["system-boot"], "Ubuntu"), ([], "Linux"), (["DATA"], "Linux")] {
            let drive = drive(volumes), asked = question(drive)
            #expect(drive.name == "SSD in Your Raspberry Pi" && drive.contentsLine == "Now: \(system)" && drive.contents?.contains(system) == true && drive.contents?.contains("boot") != true)
            #expect(asked?.title == "The SSD in your Raspberry Pi contains \(system). Erase it?" && asked?.button == "Erase \(system)" && asked?.text.contains("can’t show those files") == true)
        }
        let locked = drive([], linux: false, unknown: true)
        #expect(locked.contentsLine == "Now: unknown to this Mac" && question(locked)?.button == "Erase Everything" && locked.contents?.contains("can’t read") == true)
        // Another system may use the drive as a whole, and a Mac doesn't see it
        var whole = drive([], linux: false)
        whole.hasPartitions = false
        #expect(question(whole)?.title.contains("no partitions") == true && whole.contentsLine == "No partitions on it")
        // Empty, a volume that the Mac can show, and macOS, which goes first
        #expect(question(drive([], linux: false)) == nil && question(drive(["Photos"], linux: false)) == nil && question(drive(["Macintosh HD"], macOS: ["Macintosh HD"]))?.button == "Erase macOS")
    }

    /// The marks of the three drives in a Raspberry Pi, as Disk Arbitration names them, and some of other systems.
    @Test func whatNobodyKnows() {
        for content in ["FDisk_partition_scheme", "GUID_partition_scheme", "Apple_partition_scheme", "69646961-6700-11AA-AA11-00306543ECAC", "DDD47AC9-C75D-45FE-A2A2-D4783A985CAE", "50495245-434F-5645-5259-494D41474531", "7C3457EF-0000-11AA-AA11-00306543ECAC", "52637672-7900-11AA-AA11-00306543ECAC", "EF57347C-0000-11AA-AA11-00306543ECAC", "Linux", "0FC63DAF-8483-4772-8E79-3D69D8477DE4", "E3C9E316-0B5C-4DB8-817D-F92DF00215AE", "Windows_Extended_LBA", ""] {
            #expect(!Drive.isUnknown(content, kind: nil), "\(content)")
        }
        #expect(!Drive.isUnknown(nil, kind: nil) && !Drive.isUnknown("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", kind: "exfat"))
        // Windows' own partition that macOS can't open, and an encrypted Linux
        #expect(Drive.isUnknown("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", kind: nil) && Drive.isUnknown("CA7D7CCB-63ED-4C53-861C-1742536059CC", kind: nil) && Drive.isUnknown("0xE8", kind: nil))
    }

    /// “Macintosh HD” is on everybody's own Mac, too. The drive is called by what it is, and its volumes stand below.
    @Test func aDriveIsNotCalledByItsVolumes() {
        func drive(_ name: String, _ volumes: [String], macOS: [String] = [], linux: Bool = false, inBoard: Drive.BoardKind? = nil) -> Drive {
            Drive(id: 1, bsdName: "disk29", name: inBoard?.name ?? name, size: 2_000_398_934_016, blockSize: 512, problem: nil, icon: nil, volumes: volumes, hasLinux: linux, macOS: macOS, inBoard: inBoard)
        }
        let ssd = drive("", ["FIRMWARE", "Do Not Install Here", "Macintosh HD"], macOS: ["Macintosh HD"], inBoard: .ssd)
        #expect(ssd.name == "SSD in Your Raspberry Pi" && ssd.contentsLine == "Now: macOS" && ssd.nameInText == "SSD in your Raspberry Pi")
        #expect(BuildPlan(board: pi5, values: [:], components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: true, destination: .drive(ssd)).question == "Everything on the SSD in your Raspberry Pi will be erased.")
        #expect(drive("Samsung T7", ["Photos"]).contentsLine == "Now: Photos" && drive("Samsung T7", []).nameInText == "drive “Samsung T7”")
        // Fresh from the box, or in a form that a Mac can't read
        #expect(drive("Samsung T7", []).contentsLine == "Nothing readable on it" && drive("x", [], linux: true).contentsLine == "Now: Linux" && drive("x", ["FIRMWARE"]).contentsLine == "Now: FIRMWARE")
        #expect(Drive.isOffered(.init(isWhole: true, isInternal: false, bus: "USB", content: nil)) && Drive.isOffered(.init(isWhole: true, isInternal: false, bus: "USB", content: "")), "without any partition")
    }

    /// Whoever erases a whole system is asked for just that, with its name.
    @Test @MainActor func macOSOnTheDrive() throws {
        var drive = Drive(id: 1, bsdName: "disk999", name: "Macintosh HD", size: 256 << 30, blockSize: 512, problem: nil, icon: nil, volumes: ["Do Not Install Here", "Macintosh HD"])
        func plan() -> BuildPlan { BuildPlan(board: pi5, values: [:], components: [:], needs: BuildNeeds(list: list, board: pi5, values: [:]), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: false, destination: .drive(drive)) }
        #expect(plan().systemQuestion == nil && !plan().warning.contains("macOS on"))
        drive.macOS = ["Macintosh HD"]
        #expect(plan().systemQuestion?.title.contains("“Macintosh HD”") == true && plan().systemQuestion?.button == "Erase macOS")
        #expect(drive.contents == "On it now: macOS on “Macintosh HD” and the volume “Do Not Install Here”.")
    }

    @Test @MainActor func smallDrive() {
        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: OldLists.folder)
        func drive(_ size: Int64) -> Drive { Drive(id: 1, bsdName: "disk999", name: "", size: size, blockSize: 512, problem: nil, icon: nil) }
        #expect(model.problem(of: drive(model.minimumDriveSize)) == nil)
        #expect(model.problem(of: drive(model.minimumDriveSize - 1)) == .tooSmall)
    }

    /// A card with Raspberry Pi's system must not be taken for an empty one: of its two partitions macOS shows only the small one.
    @Test func contentsAreSaid() {
        func drive(_ volumes: [String], linux: Bool) -> Drive { Drive(id: 1, bsdName: "disk9", name: "x", size: 1, blockSize: 512, problem: nil, icon: nil, volumes: volumes, hasLinux: linux) }
        #expect(drive([], linux: false).contents == nil)
        #expect(drive(["Photos"], linux: false).contents == "On it now: the volume “Photos”.")
        #expect(drive(["bootfs"], linux: true).contents == "On it now: Raspberry Pi OS.")
        #expect(drive(["A", "B"], linux: true).contents == "On it now: Linux and the volumes “A” and “B”.")
        #expect(drive([], linux: true).contents == "On it now: Linux.")
        #expect(Drive.isLinux("Linux") && Drive.isLinux("0fc63daf-8483-4772-8e79-3d69d8477de4") && !Drive.isLinux("Apple_APFS") && !Drive.isLinux(nil))
        let full = BuildPlan(board: pi5, values: [:], components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: true, destination: .drive(drive(["bootfs"], linux: true)))
        #expect(full.warning.contains("On it now: Raspberry Pi OS. You can’t undo this."))
    }

    @Test func names() {
        typealias Volume = Drive.Volume
        func shown(_ volumes: [Volume]) -> [[String]] { let shown = Drive.shown(volumes); return [shown.volumes, shown.macOS] }
        let system = [Volume(name: "Untitled - Data", roles: ["Data"], group: "A"), Volume(name: "Untitled", roles: ["System"], group: "A"), Volume(name: "Preboot", roles: ["Preboot"], group: Drive.Volume.noGroup)], efi = Volume(name: "EFI", isEFI: true)
        #expect(shown([efi] + system) == [["Untitled"], ["Untitled"]] && shown([efi]) == [[], []] && shown([Volume(name: "FIRMWARE", isEFI: true)]) == [["FIRMWARE"], []])
        // Accounts and files without their system, alone or beside another macOS
        let left = Volume(name: "Macintosh HD - Data", roles: ["Data"], group: "B")
        #expect(shown([efi, left]) == [["Macintosh HD - Data"], ["Macintosh HD - Data"]] && shown(system + [left]) == [["Untitled", "Macintosh HD - Data"], ["Untitled", "Macintosh HD - Data"]])
        // Names that anybody may give
        for name in ["Data", "Recovery", "Photos - Data"] { #expect(shown([efi, Volume(name: name)]) == [[name], []]) }
        // Without a group nobody knows what belongs together: both are named
        #expect(shown([Volume(name: "A", roles: ["System"]), Volume(name: "B", roles: ["Data"])]) == [["A", "B"], ["A", "B"]])
    }
}

struct ComponentTests {
    private func make(_ kind: ComponentKind, _ version: String?, _ build: String? = nil) -> Component {
        Component(kind: kind, url: URL(filePath: "/x"), name: "", version: version, build: build, macOSVersion: version)
    }

    @Test func everyMacOS26IsSupported() {
        for version in ["26.5", "26.7.2", "26.7.5", "26"] { #expect(make(.macOS, version).isOne(of: ["26"])) }
        for version in ["27.3", "15.5", nil] { #expect(!make(.macOS, version).isOne(of: ["26"])) }
    }

    @Test func kitBelongsToTheSameBuild() {
        let kit = make(.kernelDebugKit, "26.7.5", "25G450")
        #expect(kit.matches(make(.macOS, "26.7.5", "25G450")))
        #expect(!kit.matches(make(.macOS, "26.5", "25F71")))
        // Installer apps: no build
        #expect(kit.matches(make(.macOS, "26.7.4")))
        #expect(!kit.matches(make(.macOS, "26.7.6")))
        #expect(!make(.kernelDebugKit, "27.3", "26C91").matches(make(.macOS, "26.7.4")))
    }

    @Test func recognizesFiles() throws {
        let needs = BuildNeeds(list: list, board: pi5, values: [:])
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kit = folder.appending(path: "KDK_26.7.5_25G450.kdk"), image = folder.appending(path: "UniversalMac_26.5_25F71_Restore.ipsw")
        try FileManager.default.createDirectory(at: kit.appending(path: "System/Library/Extensions"), withIntermediateDirectories: true)
        try Data().write(to: image)
        #expect(ComponentFinder.inspect(kit, as: .kernelDebugKit, needs)?.title == "KDK 26.7.5 (25G450)")
        // The build can’t read Apple’s files out of an IPSW, so it must not be taken
        #expect(ComponentFinder.inspect(image, as: .macOS, needs) == nil)
        #expect(ComponentFinder.inspect(folder, as: .kernelDebugKit, needs) == nil)
        #expect(ComponentFinder.inspect(kit, as: .macOS, needs) == nil)
        #expect(ComponentFinder.inspect(folder, as: .xcode, needs) == nil)
        #expect(ComponentFinder.inspect(folder, as: .radioFirmware, needs) == nil)
        for name in needs.firmwareFiles { try Data().write(to: folder.appending(path: name)) }
        #expect(ComponentFinder.inspect(folder, as: .radioFirmware, needs) != nil)
    }
}

struct InstallGuideTests {
    private let answer = """
    Finding available software
    Software Update found the following full installers:
    * Title: macOS 27 Golden Gate, Version: 27.3.1, Size: 17587505KiB, Build: 26C91, Deferred: NO
    * Title: macOS Tahoe, Version: 26.7.2, Size: 17958879KiB, Build: 25G332, Deferred: NO
    * Title: macOS Tahoe, Version: 26.7.5, Size: 17958692KiB, Build: 25G450, Deferred: NO
    * Title: macOS Sequoia, Version: 15.8.5, Size: 15286452KiB, Build: 24H350, Deferred: NO
    """

    @Test func readsAppleList() {
        let releases = MacOSRelease.parse(answer, ["26"])
        #expect(MacOSRelease.parse(answer, ["26", "27"]).map(\.build) == ["26C91", "25G450", "25G332"])
        #expect(releases.map(\.build) == ["25G450", "25G332"])
        #expect(releases.first?.bytes == Int64(17_958_692 * 1024))
        #expect(MacOSRelease.parse("nothing", ["26"]).isEmpty)
    }

    private func guide(_ kind: ComponentKind, macOS: Component? = nil, xcode: Component? = nil, hasHomebrew: Bool = true) -> InstallGuide {
        .guide(for: kind, xcode: xcode, macOS: macOS, release: MacOSRelease.parse(answer, ["26"]).last, needs: BuildNeeds(list: list, board: pi5, values: [:]), hasHomebrew: hasHomebrew)
    }

    @Test func commandsAndPages() {
        #expect(guide(.macOS).action == .terminal("sudo softwareupdate --fetch-full-installer --full-installer-version 26.7.2"))
        #expect(guide(.metalToolchain).action == nil)
        #expect(guide(.rust).action == .terminal("/opt/homebrew/bin/brew install rustup"))
        guard case .open = guide(.rust, hasHomebrew: false).action else { Issue.record("no website"); return }
        let macOS = Component(kind: .macOS, url: URL(filePath: "/x"), name: "", version: "26.7.5", build: "25G450")
        #expect(guide(.kernelDebugKit, macOS: macOS).action == .open(URL(string: "https://developer.apple.com/download/all/?q=Kernel%20Debug%20Kit%2026.7.5")!, title: "Open Website"))
        #expect(guide(.kernelDebugKit, macOS: macOS).steps.contains { $0.contains("25G450") })
    }

    /// The script goes to a shell: a path must not become a command.
    @Test func scriptSurvivesOddPaths() throws {
        let xcode = Component(kind: .xcode, url: URL(filePath: "/It's $(false) `here`/Xcode.app"), name: "")
        guard case .terminal(let command) = guide(.metalToolchain, xcode: xcode).action else { Issue.record("no command"); return }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        // The same line with a program that only prints what it is given
        try InstallGuide.script(command.replacingOccurrences(of: "xcodebuild -downloadComponent MetalToolchain", with: "/usr/bin/printenv DEVELOPER_DIR")).write(to: file, atomically: true, encoding: .utf8)
        let output = String(decoding: Tool.run("/bin/zsh", ["-f", file.path]) ?? Data(), as: UTF8.self)
        #expect(output.contains("\n/It's $(false) `here`/Xcode.app/Contents/Developer\n"))
        #expect(output.contains("Done."))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@MainActor
struct InstallerModelTests {
    private static func make(_ kind: ComponentKind, _ path: String, _ version: String? = nil, _ build: String? = nil) -> Component {
        Component(kind: kind, url: URL(filePath: path), name: "x", version: version, build: build, macOSVersion: version)
    }

    private let kit27 = make(.kernelDebugKit, "/k27", "27.3", "26C91"), kit26 = make(.kernelDebugKit, "/k26", "26.5", "25F71")
    private let others = [make(.xcode, "/x"), make(.metalToolchain, "/t"), make(.homebrewTools, "/h"), make(.radioFirmware, "/f"), make(.macOS, "/m27", "27.3", "26C91"), make(.macOS, "/m26", "26.5", "25F71")]
    private var components: [Component] { others + [kit27, kit26] }

    private func atSummary(_ engine: SimulatedBuildEngine) -> InstallerModel {
        let model = InstallerModel(engine: engine, lists: OldLists.folder)
        model.goForward()
        model.boardID = "pi5"
        model.goForward(); model.goForward()
        model.accept(components)
        model.goForward()
        model.destination = .images
        model.goForward(); model.goForward()
        return model
    }

    private func wait(for step: InstallerStep, _ model: InstallerModel) async throws {
        // Other tests may be running programs at the same time, and a build waits for their end
        for _ in 0..<3000 where model.step != step { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.step == step)
    }

    @Test func kitFollowsMacOS() {
        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: OldLists.folder)
        // macOS 26 is preferred to a newer one that isn't supported
        model.accept(others + [kit27])
        #expect(model.selectedComponents[.macOS]?.build == "25F71")
        #expect(model.selectedComponents[.kernelDebugKit] == kit27 && model.hasWarning(.kernelDebugKit))
        // Installed later: it takes the place of the one that nobody chose
        model.accept(components)
        #expect(model.selectedComponents[.kernelDebugKit] == kit26 && model.componentWarning == nil)
        // Another macOS 26 takes its own kit along
        let kit2675 = Self.make(.kernelDebugKit, "/k2675", "26.7.5", "25G450"), macOS2675 = Self.make(.macOS, "/m2675", "26.7.5", "25G450")
        model.accept([macOS2675, kit2675] + components)
        model.select(macOS2675)
        // The kit is right; that there is no list for this macOS is said at macOS
        #expect(model.selectedComponents[.kernelDebugKit] == kit2675 && !model.hasWarning(.kernelDebugKit))
        // A kit that the user chose stays, with a warning
        model.select(kit26)
        model.accept([macOS2675, kit2675] + components)
        #expect(model.selectedComponents[.kernelDebugKit] == kit26 && model.hasWarning(.kernelDebugKit))
        // Until it is gone
        model.accept(others + [macOS2675, kit2675])
        #expect(model.selectedComponents[.kernelDebugKit] == kit2675)
    }

    @Test func unsupportedMacOS() {
        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: OldLists.folder)
        model.accept(components)
        model.select(others[4])
        #expect(model.hasWarning(.macOS) && !model.hasWarning(.kernelDebugKit))
    }

    @Test func fileThatIsGoneBeforeTheBuild() {
        let model = atSummary(SimulatedBuildEngine())
        #expect(!model.filesAreThere())
        #expect(model.step == .components)
    }

    @Test func pagesWaitForAnAnswer() {
        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: OldLists.folder)
        model.goForward()
        #expect(model.step == .board && !model.canContinue)
        // Never ran, so it can't be chosen
        model.boardID = "cm5"
        #expect(!model.canContinue)
        model.boardID = "pi5"
        model.goForward()
        model.select(others[5])
        model.optionValues["ecid"] = .text("nonsense")
        #expect(model.step == .options && !model.canContinue)
        model.optionValues["ecid"] = .text("0x1234")
        model.goForward()
        #expect(model.step == .components && !model.canContinue)
        model.accept(components.filter { $0.kind != .metalToolchain })
        #expect(model.missingComponents == [.metalToolchain] && !model.canContinue)
        model.accept(components)
        model.goForward()
        #expect(model.step == .destination && !model.canContinue)
        model.destination = .images
        model.goForward()
        #expect(model.step == .imageSettings)
        model.goBack()
        #expect(model.step == .destination)
    }

    /// People keep image files, copy them and give them away.
    @Test func networkKeyIsOnlyForDrives() throws {
        let model = atSummary(SimulatedBuildEngine())
        model.offersWiFi = true
        model.firstSettings = FirstSettings(computerName: "Pi", wifiName: "Home", wifiPassword: "password")
        let image = try #require(model.makePlan())
        #expect(model.destination == .images && model.leavesOutWiFi && image.firstSettings.wifiFile == nil && image.firstSettings.list == "name\tPi\nhost\tPi\n")
        model.destination = nil
        #expect(!model.leavesOutWiFi && model.usedSettings.wifiFile != nil)
        // Without the driver for the radio chip, or without the script, there is nothing to join
        model.optionValues["wireless"] = .toggle(false)
        #expect(!model.hasWiFi && model.usedSettings.wifiFile == nil)
        model.optionValues["wireless"] = .toggle(true)
        model.offersWiFi = false
        #expect(!model.hasWiFi && model.usedSettings.wifiFile == nil && model.usedSettings.computerName == "Pi")
    }

    // MARK: A drive in a Raspberry Pi

    /// Stays in its last step until it is cancelled.
    private struct WaitingEngine: BuildEngine {
        let touches: Bool
        var isSimulated: Bool { true }
        func makesInstaller(for plan: BuildPlan) -> Bool { true }
        func build(_ plan: BuildPlan) -> AsyncThrowingStream<BuildProgress, any Error> { AsyncThrowingStream { $0.yield(BuildProgress(stage: "x", fraction: 0.5, touchesDrive: touches)) } }
    }

    func drive(_ id: UInt64, _ kind: Drive.BoardKind?, volumes: [String] = [], linux: Bool = false) -> Drive {
        Drive(id: id, bsdName: "disk\(900 + id)", name: kind?.name ?? "T7", size: 512 << 30, blockSize: 512, problem: kind == nil || kind == .ssd ? nil : .notNVMe, icon: nil, volumes: volumes, hasLinux: linux, inBoard: kind)
    }

    /// At the drives page, with a Raspberry Pi that offers its drives.
    func atDrives(engine: any BuildEngine = SimulatedBuildEngine(), _ drives: [Drive], boards: Int = 1) -> InstallerModel {
        let model = InstallerModel(engine: engine, lists: OldLists.folder, pi: PiConnection(ports: OfferingPis(count: boards)))
        model.goForward()
        model.boardID = "pi5"
        model.goForward(); model.goForward()
        model.accept(components)
        model.goForward()
        model.monitor.pretend(drives)
        return model
    }

    nonisolated private struct OfferingPis: PiPorts {
        let count: Int
        func devices() -> [PiDevice] { (0..<count).map { PiDevice(id: UInt64($0 + 1), place: $0, state: .offering, chip: "") } }
        func open(_ device: PiDevice) async throws -> any PiLink { throw PiLinkProblem.gone }
    }

    /// Continue must not lead to a drive that the page doesn't show.
    @Test func whatIsNotOfferedIsNotChosen() {
        let model = atDrives([drive(1, nil), drive(2, .ssd)])
        #expect(model.step == .destination && model.offeredDrives.count == 2)
        for chosen in [InstallerModel.DestinationChoice.drive(1), .images] {
            model.destination = chosen
            model.pi.look()
            model.offerChanged()
            #expect(model.offersPiDrives && model.offeredDrives.map(\.id) == [2] && model.destination == nil && !model.canContinue)
        }
        model.destination = .drive(2)
        model.offerChanged()
        #expect(model.canContinue)
        // Two boards, and nobody knows whose SSD it is
        let two = atDrives([drive(2, .ssd), drive(3, .ssd)], boards: 2)
        two.pi.look()
        two.destination = .drive(2)
        #expect(two.offeredDrives.allSatisfy { two.problem(of: $0) == .severalBoards } && !two.canContinue)
        #expect(Drive.BoardKind.ssd.name(2) == "SSD 2 in Your Raspberry Pi")
    }

    /// The board may start its card in place of our installer, and then nobody would know why.
    @Test func whatStartsFirstIsSaid() throws {
        func steps(_ others: [Drive]) throws -> String {
            let model = atDrives([drive(2, .ssd)] + others)
            model.destination = .drive(2)
            return FinishedPage.text(try #require(model.makePlan()), .done, makesInstaller: true, hasTouchedDrive: true).steps.joined(separator: "\n")
        }
        #expect(try steps([drive(3, .card, volumes: ["bootfs"], linux: true)]).contains("from its SD card instead"))
        #expect(try steps([drive(3, .usb, volumes: ["bootfs"], linux: true)]).contains("from its USB drive instead"))
        // A card with photos starts nothing, and neither does a drive on this Mac
        #expect(try !steps([drive(3, .card, volumes: ["PHOTOS"]), drive(4, nil, volumes: ["bootfs"], linux: true)]).contains("instead"))
    }

    /// The last page can't be scrolled, and its steps depend on where the drive is.
    @Test func theLastPageHasRoomForAllSteps() throws {
        for others in [[], [drive(3, .card, volumes: ["bootfs"], linux: true)], [drive(3, .usb, volumes: ["bootfs"], linux: true)]] {
            for (id, kind) in [(2, Drive.BoardKind.ssd), (5, nil)] as [(Drive.ID, Drive.BoardKind?)] {
                let model = atDrives([drive(id, kind)] + others)
                model.destination = .drive(id)
                let steps = FinishedPage.text(try #require(model.makePlan()), .done, makesInstaller: true, hasTouchedDrive: true).steps
                let size = NSHostingView(rootView: NextSteps(steps: steps)).fittingSize
                #expect(size.height <= Metrics.content.height && size.width <= Metrics.content.width, "\(size) for \(steps.count) steps")
            }
        }
        let model = atDrives([])
        model.destination = .images
        let size = NSHostingView(rootView: NextSteps(steps: FinishedPage.text(try #require(model.makePlan()), .done, makesInstaller: true, hasTouchedDrive: false).steps)).fittingSize
        #expect(size.height <= Metrics.content.height, "\(size) for an image")
    }

    /// The last page has to say it: the user may wonder an hour later why the installer doesn't start.
    @Test func whatWasNotVerifiedIsSaid() async throws {
        for skips in [false, true] {
            let model = atDrives(engine: SimulatedBuildEngine(seconds: 0.4), [drive(2, .ssd)])
            model.destination = .drive(2)
            model.goForward()
            model.startBuild()
            while !model.progress.isVerifying, model.step == .building { await Task.yield() }
            #expect(model.hasTouchedDrive && model.progress.stage == "Verifying the image on the drive")
            if skips { model.engine.skipVerification() }
            while model.step == .building { await Task.yield() }
            #expect(model.outcome == .done && model.wasNotVerified == skips)
            let text = FinishedPage.text(try #require(model.plan), .done, makesInstaller: true, hasTouchedDrive: true, isVerified: !model.wasNotVerified)
            #expect(text.subtitle.contains("wasn’t verified") == skips && text.title == "Your Drive Is Ready")
        }
    }

    /// Without the chip an installation ends in the middle, and over a cable nobody can see whether it is there.
    @Test func theChipIsAskedFor() throws {
        let own = try Distribution.load(from: Distribution.bundled), board = try #require(own.boards.first { $0.id == "pi5" })
        func warning(_ values: OptionValues) -> String { BuildPlan(board: board, values: values, components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: false, destination: .drive(drive(2, .ssd))).warning }
        #expect(warning(["nvram": .choice("w25q128")]).contains("must have a W25Q128 flash chip") && !warning([:]).contains("W25Q128"))
    }

    @Test func aStoppedWritingIsNotForgotten() async throws {
        for touches in [false, true] {
            let model = atDrives(engine: WaitingEngine(touches: touches), [drive(2, .ssd)])
            model.destination = .drive(2)
            model.goForward()
            model.startBuild()
            while model.progress.fraction != 0.5 { await Task.yield() }
            #expect(model.hasTouchedDrive == touches && model.quitWarning.contains("incomplete") == touches)
            model.cancelBuild()
            #expect(model.step == (touches ? .finished : .summary))
        }
    }

    /// The cable slips a minute after the start: nobody should wait for the end of the build to hear it.
    @Test func aDriveThatGoesEndsTheBuild() async throws {
        let model = atDrives(engine: WaitingEngine(touches: false), [drive(2, .ssd)])
        model.destination = .drive(2)
        model.goForward()
        model.startBuild()
        while model.progress.fraction != 0.5 { await Task.yield() }
        model.monitor.pretend([drive(3, .ssd)])
        model.drivesChanged()
        guard case .failed(let message, _) = model.outcome else { Issue.record("it goes on"); return }
        #expect(message.contains("Nothing was changed") && model.step == .finished && !model.hasTouchedDrive)
    }

    /// It has to be said before anything is written, also where no drive is erased.
    @Test func lowerProtectionIsSaid() throws {
        let plan = try #require(atSummary(SimulatedBuildEngine()).makePlan())
        #expect(plan.weaknesses.contains(BuildPlan.runsAnyProgramText) == list.lowersProtection)
        #expect(list.bootArguments?.arguments.contains { $0.value.hasPrefix("amfi_get_out_of_my_way") } == list.lowersProtection)
        // Those of the board's components as well
        let sentences = pi5.components(with: [:]).compactMap(\.lowersProtection)
        #expect(!sentences.isEmpty)
        for sentence in sentences { #expect(plan.weaknesses.contains(sentence)) }
        let drive = Drive(id: 1, bsdName: "disk999", name: "Stick", size: 256 << 30, blockSize: 512, problem: nil, icon: nil)
        let erasing = BuildPlan(board: pi5, values: [:], components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: true, destination: .drive(drive))
        #expect(erasing.question.contains("Stick") && erasing.warning.contains("disk999") && erasing.warning.contains("not from a drive on its USB ports") && !plan.warning.contains("USB ports") && erasing.weaknesses.contains(BuildPlan.runsAnyProgramText) && erasing.warning.contains("less protected than a Mac") && erasing.warning.count < 420, "short enough to be read")
    }

    /// With anything else than the release's own commits it isn't the release any more, and the plan says so.
    @Test func changedVersions() {
        let model = atSummary(SimulatedBuildEngine())
        #expect(model.makePlan()?.release == distribution.release)
        model.setSource(.version("main"), of: "RP1")
        #expect(model.makePlan()?.release == distribution.release + ", changed")
        #expect(model.makePlan()?.projects.first { $0.project.name == "RP1" }?.source == .version("main"))
        model.setSource(nil, of: "RP1")
        #expect(model.makePlan()?.release == distribution.release)
    }

    @Test func listsThatAreNotThere() {
        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: URL(filePath: "/nowhere"))
        #expect(model.distributionProblem != nil && !model.canContinue)
        model.useLists(in: nil)
        #expect(model.distributionProblem == nil && model.canContinue)
    }

    @Test func driveThatIsGone() {
        let model = atSummary(SimulatedBuildEngine())
        #expect(model.step == .summary && model.canContinue)
        model.destination = .drive(1)
        #expect(!model.canContinue)
        model.drivesChanged()
        #expect(model.step == .destination && model.destination == nil)
    }

    @Test func buildEnds() async throws {
        let model = atSummary(SimulatedBuildEngine(seconds: 0.05))
        model.startBuild()
        #expect(model.step == .building)
        try await wait(for: .finished, model)
        #expect(model.outcome == .done)
    }

    @Test func buildFails() async throws {
        let model = atSummary(SimulatedBuildEngine(seconds: 0.05, failingStage: "Building RP1"))
        model.startBuild()
        try await wait(for: .finished, model)
        guard case .failed = model.outcome else { Issue.record("no failure"); return }
        model.returnToSummary()
        #expect(model.step == .summary)
    }

    @Test func cancelGoesBack() async throws {
        let model = atSummary(SimulatedBuildEngine(seconds: 0.5))
        model.startBuild()
        try await Task.sleep(for: .milliseconds(50))
        model.cancelBuild()
        #expect(model.step == .summary)
        try await Task.sleep(for: .milliseconds(700))
        #expect(model.step == .summary && model.outcome == nil)
    }

    /// In the window of the app that runs the tests.
    @Test func closingAsksDuringABuild() async throws {
        let delegate = try #require(AppDelegate.shared), window = try #require(NSApplication.shared.windows.first { $0.frame.width == Metrics.window.width })
        #expect(window.standardWindowButton(.closeButton)?.isEnabled == true)
        #expect(window.standardWindowButton(.miniaturizeButton)?.isEnabled == true)
        #expect(window.standardWindowButton(.zoomButton)?.isEnabled == false)
        #expect(!window.styleMask.contains(.resizable))

        let own = delegate.model; defer { delegate.model = own }
        let model = atSummary(SimulatedBuildEngine(seconds: 30))
        delegate.model = model
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
        model.startBuild()
        window.performClose(nil)
        let sheet = try #require(window.attachedSheet)
        #expect(window.isVisible && model.step == .building)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.step == .building)
        model.cancelBuild()
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
    }

    @Test func remainingTime() {
        func text(_ seconds: Double?) -> String { BuildProgress(stage: "", fraction: 0, secondsRemaining: seconds).timeText }
        #expect(text(nil) == "Calculating time remaining…")
        #expect(text(20) == "Less than a minute remaining")
        #expect(text(70) == "About a minute remaining")
        #expect(text(51 * 60) == "About 51 minutes remaining")
    }
}

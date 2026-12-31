import Foundation
import Testing
@testable import pitayaOS_Installer

/// The files that a board stands on, added up. The app's own lists, changed where a test wants it.
struct LayersTests {
    private typealias Object = [String: Any]

    /// release, macOS, common, chip and board, and what comes beside them.
    private struct Files {
        var release, macOS, common, chip, board: [String: Any]
        var more: [String: [String: Any]] = [:]

        init() throws {
            func read(_ name: String) throws -> [String: Any] { try #require(JSONSerialization.jsonObject(with: Data(contentsOf: Distribution.bundled.appending(path: name))) as? [String: Any]) }
            (release, macOS, common, chip, board) = (try read("release.json"), try read("25G450.json"), try read("common.json"), try read("bcm2712.json"), try read("pi5.json"))
            // Only 26, so that a test can set another one beside it: `add27`
            release["macOS"] = (release["macOS"] as! [Object]).filter { $0["build"] as? String == "25G450" }
            release["boards"] = (release["boards"] as! [Object]).map { board in var board = board; if board["macOS"] != nil { board["macOS"] = (board["macOS"] as! Object).filter { $0.key == "25G450" } }; return board }
            common["components"] = (common["components"] as! [Object]).filter { ($0["macOS"] as? Object)?["from"] == nil }
            chip["components"] = (chip["components"] as! [Object]).filter { ($0["macOS"] as? Object)?["from"] == nil }
        }

        func sum<Result>(_ work: (ListsSum, URL) throws -> Result) throws -> Result {
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
            for (name, file) in ["release.json": release, "macOS/25G450.json": macOS, "common.json": common, "chips/bcm2712.json": chip, "boards/raspberrypi/pi5.json": board].merging(more, uniquingKeysWith: { $1 }) {
                let place = folder.appending(path: name)
                try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: file).write(to: place)
            }
            return try work(ListsSum(folder), folder)
        }

        var problems: [String] { get throws { try sum { sum, _ in ListsCheck.problems(in: sum) } } }

        /// macOS 27 beside 26, and a part of ours that only 27 has.
        mutating func add27(from: String = "27", project: Bool = true, clocks: String = "macOS") {
            var other = macOS
            (other["version"], other["build"]) = ("27.0", "26A100")
            var groups = other["appleKexts"] as! [String: Object]
            for (id, group) in [("com.apple.iokit.IOTimeSyncFamily", clocks), ("com.apple.plugin.IOgPTPPlugin", clocks)] { for name in groups.keys { groups[name]!["identifiers"] = (groups[name]!["identifiers"] as! [String]).filter { $0 != id } + (name == group ? [id] : []) } }
            other["appleKexts"] = groups
            if project { other["projects"] = (macOS["projects"] as! [Any]) + [["name": "PitayaNew", "url": "https://github.com/pitayaOS/PitayaNew.git", "commit": String(repeating: "a", count: 40), "builds": ["PitayaNew"], "steps": ["Tools/build.sh"], "products": ["PitayaNew": "build/PitayaNew.kext"]] as Object] }
            more["macOS/26A100.json"] = other
            release["macOS"] = (release["macOS"] as! [Any]) + [["version": "27.0", "build": "26A100", "file": "macOS/26A100.json"]]
            var boards = release["boards"] as! [Object]
            boards[0]["macOS"] = ["25G450": "experimental", "26A100": "untested"]
            release["boards"] = boards
            common["components"] = (common["components"] as! [Any]) + [["id": "new", "title": "New", "detail": "Only for 27", "needed": "always", "builds": ["PitayaNew"], "macOS": ["from": from]] as Object]
        }

        mutating func change(_ layer: WritableKeyPath<Files, [String: Any]>, _ id: String, in kind: String = "components", _ change: (inout [String: Any]) -> Void) {
            self[keyPath: layer][kind] = (self[keyPath: layer][kind] as! [[String: Any]]).map { thing in var thing = thing; if thing["id"] as? String == id { change(&thing) }; return thing }
        }
        mutating func remove(_ layer: WritableKeyPath<Files, [String: Any]>, _ id: String, in kind: String = "components") { self[keyPath: layer][kind] = (self[keyPath: layer][kind] as! [[String: Any]]).filter { $0["id"] as? String != id } }
    }

    @Test func ownListsFitTogether() throws {
        let same = try Files().problems
        #expect(ListsCheck.problems(in: Distribution.bundled) == [] && same == [])
        let sum = ListsSum(Distribution.bundled), old = try Files().sum { sum, _ in sum }, board = try #require(old.sums.first)
        #expect(sum.sums.count == 2 && old.sums.count == 1 && board.components.count == 19 && board.options.map { $0["id"].text } == ["usb", "video", "wireless", "card", "header", "nvram", "console", "verbose"])
        // A part that the board and the chip both name is there once
        #expect(board.components.filter { $0["builds"].strings.contains("BroadcomBCM2712GPIO") }.count == 2)
        let distribution = try Distribution.load(from: Distribution.bundled), pi5 = try #require(distribution.board("pi5", with: "25G450")), needs = BuildNeeds(list: try #require(distribution.macOS.first { $0.build == "25G450" }), board: pi5, values: [:])
        #expect(needs.projects.count { $0.builds.contains("BroadcomBCM2712GPIO") } == 1 && pi5.boardFirmware?.files.count == 5 && pi5.status == .experimental)
    }

    /// A kext of ours that is new in 27 and doesn't work on 26.
    @Test func partOnlyFor27() throws {
        var files = try Files()
        files.add27()
        #expect(try files.problems == [])
        try files.sum { _, folder in
            let distribution = try Distribution.load(from: folder)
            #expect(distribution.macOS.map(\.version) == ["27.0", "26.7.5"])
            for (build, isThere) in [("25G450", false), ("26A100", true)] {
                let list = try #require(distribution.macOS.first { $0.build == build }), board = try #require(distribution.board("pi5", with: build)), needs = BuildNeeds(list: list, board: board, values: [:])
                #expect(board.parts(with: [:]).contains("PitayaNew") == isThere && needs.projects.contains { $0.name == "PitayaNew" } == isThere && needs.unbuildable.isEmpty, "\(build)")
                #expect(board.components.contains { $0.id == "new" } == isThere)
            }
            #expect(distribution.board("pi5", with: "26A100")?.isAvailable == false && distribution.board("pi5", with: "25G450")?.isAvailable == true, "how well it is tested belongs to the two together")
        }
        // Its project is missing in 27, or its range has made it vanish
        var gap = try Files(); gap.add27(project: false)
        #expect(try gap.problems.contains { $0.contains("PitayaNew, which nothing builds for macOS 27.0") })
        try gap.sum { _, folder in #expect(throws: Distribution.Problem.self) { try Distribution.load(from: folder) } }
        var lost = try Files(); lost.add27(from: "28")
        #expect(try lost.problems.contains { $0.contains("PitayaNew is built, and no board has a use for it") })
    }

    /// With two macOS for a board the person is asked, and only on a Mac that can make it. With one there is no such page.
    @Test @MainActor func macOSIsAsked() throws {
        func component(_ kind: ComponentKind, _ version: String, _ build: String) -> Component { Component(kind: kind, url: URL(filePath: "/x/\(kind)-\(build)"), name: "", version: version, build: build, macOSVersion: version) }
        let all = [component(.macOS, "27.0", "26A100"), component(.macOS, "26.7.5", "25G450"), component(.kernelDebugKit, "27.0", "26A100"), component(.kernelDebugKit, "26.7.5", "25G450")]
        try Files().sum { _, folder in
            let one = InstallerModel(engine: SimulatedBuildEngine(), lists: folder)
            one.boardID = "pi5"; one.goForward(); one.goForward()
            #expect(one.step == .options && one.systems.map(\.build) == ["25G450"] && one.system == nil && one.majors == ["26"])
        }

        var files = try Files(); files.add27()
        var boards = files.release["boards"] as! [Object]; boards[0]["macOS"] = ["25G450": "experimental", "26A100": "experimental"]; files.release["boards"] = boards
        try files.sum { _, folder in
            let model = InstallerModel(engine: SimulatedBuildEngine(), lists: folder)
            model.macVersion = 26
            model.goForward(); model.boardID = "pi5"; model.accept(all); model.goForward()
            #expect(model.step == .macOS && model.systems.map(\.version) == ["26.7.5", "27.0"] && !model.canContinue, "nobody has decided it yet")
            let (old, new) = (model.systems[0], model.systems[1])
            model.select(new)
            #expect(model.system == nil && model.problem(of: new) != nil && model.problem(of: old) == nil, "a Mac with macOS 26 can’t unpack 27")
            model.macVersion = 27
            for (system, other) in [(new, old), (old, new), (new, old)] {
                model.select(system)
                #expect(model.canContinue && model.system?.build == system.build && model.list?.list.build == system.build && model.list?.isExact == true && model.componentWarning == nil)
                #expect(model.found[.macOS]?.map(\.build) == [system.build] && model.selectedComponents[.kernelDebugKit]?.build == system.build && model.found[.kernelDebugKit]?.contains { $0.build == other.build } == false)
                #expect(model.board?.parts(with: [:]).contains("PitayaNew") == (system.build == "26A100"))
            }
            // Without its installer the page of the components still asks for the right one
            model.accept([all[1], all[3]])
            #expect(model.system?.build == "26A100" && model.list?.list.build == "26A100" && model.missingComponents.contains(.macOS))
            model.goForward(); #expect(model.step == .options); model.goBack(); #expect(model.step == .macOS)
        }
    }

    /// A second macOS that nobody has tried on a board takes nothing away from it, and one that only another board goes with isn't chosen for this one.
    @Test @MainActor func macOSOfTheBoardIsChosen() throws {
        func macOS(_ version: String, _ build: String) -> Component { Component(kind: .macOS, url: URL(filePath: "/x/\(build)"), name: "", version: version, build: build, macOSVersion: version) }
        for (tested, chosen) in [("untested", "25G450"), ("experimental", "26A100")] {
            var files = try Files(); files.add27()
            var boards = files.release["boards"] as! [Object]
            boards[0]["macOS"] = ["25G450": "experimental", "26A100": tested]
            files.release["boards"] = boards
            try files.sum { _, folder in
                let model = InstallerModel(engine: SimulatedBuildEngine(), lists: folder)
                #expect(model.boards.first?.isAvailable == true)
                model.boardID = "pi5"
                model.accept([macOS("27.0", "26A100"), macOS("26.7.5", "25G450")])
                #expect(model.selectedComponents[.macOS]?.build == chosen && model.list?.isExact == true && model.board != nil && model.componentWarning == nil, "\(tested)")
            }
        }
        // Between two lists: the one that isn't newer than the macOS
        var files = try Files(); var other = files.macOS
        (other["version"], other["build"]) = ("26.9", "25J1"); files.more["macOS/25J1.json"] = other
        files.release["macOS"] = (files.release["macOS"] as! [Any]) + [["version": "26.9", "build": "25J1", "file": "macOS/25J1.json"]]
        var boards = files.release["boards"] as! [Object]; boards[0]["macOS"] = ["25G450": "experimental", "25J1": "experimental"]; files.release["boards"] = boards
        try files.sum { _, folder in
            let lists = try Distribution.load(from: folder)
            #expect(lists.list(for: macOS("26.7.6", "25G999"))?.list.version == "26.7.5" && lists.list(for: macOS("26.10", "25K1"))?.list.version == "26.9" && lists.list(for: macOS("26.1", "25B1"))?.list.version == "26.7.5")
        }
    }

    /// Whoever chose a folder with a mistake sees it, and the app doesn't fall over it.
    @Test @MainActor func folderWithAMistake() throws {
        var files = try Files()
        files.board["options"] = (files.board["options"] as! [Any]) + [(files.chip["options"] as! [Any])[0]]
        try files.sum { _, folder in
            let model = InstallerModel(engine: SimulatedBuildEngine())
            model.boardID = "pi5"; model.goForward(); model.goForward()
            model.useLists(in: folder)
            #expect(model.step == .welcome && model.distributionProblem?.contains("usb is there twice") == true && !model.canContinue)
            model.useLists(in: nil)
            #expect(model.canContinue)
        }
    }

    /// Lists that fit together and still would do something else than they say. The app takes from the web only what it knows of each of these.
    @Test func quietChangesAreNotKnown() throws {
        let known = ListsCheck.Known(ListsSum(Distribution.bundled))
        func isNoticed(_ change: (inout Files) -> Void) throws -> Bool { var files = try Files(); change(&files); return try files.sum { sum, _ in !ListsCheck.problems(in: sum).isEmpty || !known.strangers(in: ListsCheck.Known(sum)).isEmpty } }
        #expect(try !isNoticed { _ in })
        #expect(try !isNoticed { $0.change(\.chip, "sound") { $0["detail"] = "Through the monitor" } })
        for option in ["card=off", "header=on"] { #expect(try isNoticed { $0.change(\.board, "card") { $0["option"] = option } }) }
        #expect(try isNoticed { $0.change(\.chip, "sound") { $0["builds"] = ["BroadcomBCM2712Sound", "BroadcomBCM2712SDHCI"] } })
        #expect(try isNoticed { $0.change(\.board, "nvram", in: "options") { $0["default"] = "w25q128" } })
        #expect(try isNoticed { $0.change(\.board, "wireless") { $0["only"] = "recovery" } } && isNoticed { $0.change(\.board, "wireless") { $0["firmware"] = nil } })
        #expect(try isNoticed { $0.chip["chip"] = "BCM2712D0" } && isNoticed { $0.macOS["minimumDriveBytes"] = 1_000_000_000_000_000_000 })
        func groups(_ files: inout Files, _ name: String, _ change: (inout Object) -> Void) { var all = files.macOS["appleKexts"] as! [String: Object]; change(&all[name]!); files.macOS["appleKexts"] = all }
        #expect(try isNoticed { groups(&$0, "everyday") { $0["status"] = "planned" } } && isNoticed { groups(&$0, "everyday") { $0["leaveOut"] = [["identifier": "com.apple.security.sandbox", "with": "kernel", "why": "x"]] } })
        #expect(try isNoticed { var boot = $0.macOS["bootArguments"] as! Object; boot["arguments"] = (boot["arguments"] as! [Object]).map { $0.merging(["needed": false]) { $1 } }; $0.macOS["bootArguments"] = boot })
        #expect(try isNoticed { files in files.macOS["projects"] = (files.macOS["projects"] as! [Object]).map { project in var project = project; if var products = project["products"] as? [String: String], products["BroadcomBCM2712Display"] != nil { products["BroadcomBCM2712Display"] = products["BroadcomBCM2712Clocks"]; project["products"] = products }; return project } })
        #expect(try isNoticed { var firmware = $0.chip["boardFirmware"] as! Object; firmware["files"] = [(firmware["files"] as! [Any])[0]]; $0.chip["boardFirmware"] = firmware })
    }

    /// Seen on a Raspberry Pi without Wi-Fi: 27's WindowServer waits for them, and the screen stays dark.
    @Test func the27thNeedsItsClocksForEverybody() throws {
        for (group, isRight) in [("macOS", true), ("wireless", false), ("everyday", false), ("", false)] {
            var files = try Files(); files.add27(clocks: group)
            #expect(try files.problems.contains { $0.contains("WindowServer would wait") } == !isRight, "\(group)")
        }
        #expect(try !Files().problems.contains { $0.contains("WindowServer") }, "26 draws without them")
    }

    @Test func rangesCountInNumbers() throws {
        #expect(ListsSum.numbers("26.10")!.lexicographicallyPrecedes(ListsSum.numbers("26.9")!) == false && ListsSum.numbers("27.0") == ListsSum.numbers("27") && ListsSum.numbers("27 or so") == nil && ListsSum.numbers("") == nil)
        for (range, says) in [(["from": "27 or so"], "range of macOS is none"), ([:], "range of macOS is none"), (["from": "28", "before": "27"], "range of macOS is empty")] {
            var files = try Files(); files.add27(); files.change(\.common, "new") { $0["macOS"] = range }
            #expect(try files.problems.contains { $0.contains(says) }, "\(range)")
        }
        // The same component twice: right side by side, and wrong if both fit
        for (from, isRight) in [("27", true), ("26", false)] {
            var files = try Files(); files.add27()
            var sound = try #require((files.chip["components"] as! [Object]).first { $0["id"] as? String == "sound" })
            if isRight { files.change(\.chip, "sound") { $0["macOS"] = ["before": "27"] } }
            sound["macOS"] = ["from": from]
            files.chip["components"] = (files.chip["components"] as! [Any]) + [sound]
            let isTwice = try files.problems.contains { $0.contains("sound is there twice") }
            #expect(isTwice == !isRight)
            if isRight { #expect(try files.problems == []) }
        }
    }

    /// Each rule says what has to be there. So nothing slips past it by being gone, or by lying in another file.
    @Test func nothingMayBeGone() throws {
        func problem(_ change: (inout Files) -> Void) throws -> String { var files = try Files(); change(&files); return try files.problems.joined(separator: " ") }
        #expect(try problem { $0.add27(); $0.change(\.common, "keys") { $0["macOS"] = ["before": "27"] } }.contains("27.0: keys isn’t there"))
        for id in ["keys", "memoryDisk", "setup"] { #expect(try problem { $0.remove(\.common, id) }.contains("\(id) isn’t there")) }
        for id in ["display", "io", "watchdog", "graphics", "bootLoader"] { #expect(try problem { $0.remove(\.chip, id) }.contains("\(id) isn’t there")) }
        #expect(try problem { $0.change(\.common, "keys") { $0["only"] = "recovery" } }.contains("keys isn’t there"))
        #expect(try problem { $0.change(\.common, "keys") { $0["builds"] = [] } }.contains("keys isn’t there"))
        #expect(try problem { $0.change(\.common, "keys") { $0["lowersProtection"] = " " } }.contains("warns of nothing"))
        #expect(try problem { $0.change(\.board, "deviceTree") { $0["lowersProtection"] = nil } }.contains("nobody is warned"))
        #expect(try problem { $0.change(\.board, "deviceTree") { $0["builds"] = ["adtc", "rpi5-macos.adt", "rpi5-macos-update.adt"] } }.contains("not one device tree"))
        #expect(try problem { $0.change(\.board, "card", in: "options") { $0["default"] = "on" } }.contains("card slot"))
        #expect(try problem { $0.remove(\.board, "passwordPage", in: "missing") }.contains("nobody is told"))
        #expect(try problem { $0.remove(\.chip, "video", in: "options") }.contains("no option video=on"))
        #expect(try problem { $0.chip["boardFirmware"] = nil }.contains("firmware has no files"))
        // Where it was before the lists had layers: nobody looks there any more
        #expect(try problem { $0.macOS["boardFirmware"] = $0.chip["boardFirmware"]; $0.chip["boardFirmware"] = nil }.contains("firmware has no files"))
        #expect(try problem { $0.board["on"] = ["chips/bcm2712.json"] }.contains("doesn’t stand on common.json"))
        #expect(try problem { $0.board["on"] = ["common.json", "../chips/bcm2712.json"] }.contains("no place for a list"))
        #expect(try problem { $0.common["on"] = ["chips/bcm2712.json"] }.contains("stands on others"))
        #expect(try problem { $0.release["schema"] = 1 }.contains("format 1"))
        #expect(try problem { var boards = $0.release["boards"] as! [Object]; boards[0]["macOS"] = Object(); $0.release["boards"] = boards }.contains("no macOS goes with it"))
        #expect(try problem { let keys = ($0.common["components"] as! [Object]).first { $0["id"] as? String == "keys" }!; $0.board["components"] = ($0.board["components"] as! [Any]) + [keys] }.contains("keys is there twice"))
    }

    /// The app's own warnings stay, whatever a list says, and none comes twice.
    @Test func ownWarningsStay() throws {
        var files = try Files()
        files.change(\.common, "keys") { $0["lowersProtection"] = "All is as safe as on any Mac, and nobody has to think of it." }
        try files.sum { sum, folder in
            #expect(ListsCheck.problems(in: sum) == [], "nobody can judge a sentence")
            for (place, count) in [(folder, 3), (Distribution.bundled, 2)] {
                let distribution = try Distribution.load(from: place), board = try #require(distribution.board("pi5", with: "25G450")), list = try #require(distribution.macOS.first { $0.build == "25G450" })
                let plan = BuildPlan(board: board, values: [:], components: [:], needs: BuildNeeds(list: list, board: board, values: [:]), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: false, destination: .images(ImageSettings()))
                #expect(plan.weaknesses.count == count && plan.weaknesses[0].hasPrefix("You can turn on FileVault") && plan.weaknesses[1].contains("not signed by Apple"))
            }
        }
    }

    /// One line in a file for many boards, and what it means for this one.
    @Test func changesAreThoseOfTheSum() throws {
        var files = try Files()
        files.change(\.board, "video", in: "options") { _ in }
        files.change(\.chip, "video", in: "options") { $0["default"] = "off" }
        files.change(\.chip, "sound") { $0["only"] = nil }
        files.remove(\.common, "sensors")
        try files.sum { sum, _ in
            let rows = ListsChange.rows(from: ListsSum(Distribution.bundled), to: sum, board: "pi5", build: "25G450")
            #expect(rows.count == 3 && rows.contains { $0 == ("H.265 Video", "default: on → off") } && rows.contains { $0 == ("Sound", "only: everyday → nothing") } && rows.contains { $0 == ("Sensors", "Not there any more") }, "\(rows)")
        }
        #expect(ListsChange.rows(from: ListsSum(Distribution.bundled), to: ListsSum(Distribution.bundled), board: "pi5", build: "25G450").isEmpty)
    }

    /// Another board's trees have other names.
    @Test func eachBoardHasItsTrees() {
        #expect(StageTrees.parts(among: ["adtc", "cm5-macos-recovery.adt", "cm5-macos-update.adt", "cm5-macos.adt"]) == [.recovery: "cm5-macos-recovery.adt", .update: "cm5-macos-update.adt", .macOS: "cm5-macos.adt"])
        #expect(StageTrees.parts(among: ["cm5-macos-recovery.adt", "cm5-macos.adt"]) == nil && StageTrees.parts(among: ["a-macos-recovery.adt", "a-macos-update.adt", "a-macos.adt", "b-macos.adt"]) == nil)
    }
}

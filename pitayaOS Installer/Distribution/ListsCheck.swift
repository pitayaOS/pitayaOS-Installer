import Foundation

/// Whether the lists of a folder fit together: the same rules as Tools/check.py of distribution-pitayaOS, which its writers run before they publish. What is wrong, a sentence each.
/// Each rule looks at the sum of a board and a macOS, and says what has to be there, not only what must not. check.py refuses keys that nobody knows as well; here a new one that only informs would shut out every older app.
/// It can't say whether a commit is ours: `ProjectBuilder` asks the repository for that, before anything of it is used.
nonisolated enum ListsCheck {
    /// Whoever wants another place or package changes the app: a list alone must not lead a Mac there.
    private static let pages = ["https://apps.apple.com/", "https://developer.apple.com/", "https://support.apple.com/", "https://brew.sh/"], packages: Set = ["uv", "meson", "ninja", "cmake", "pkgconf"]
    private static let radio = "https://archive.raspberrypi.com/debian/", licenses = "https://gitlab.com/kernel-firmware/linux-firmware/"
    private static let statuses: Set = ["tested", "untested", "experimental"]

    /// What no board can do without: for which of the two kernel collections, and the parts. Without parts any will do, as each chip has its own.
    private static let needed: [(id: String, only: String, parts: Set<String>)] = [
        ("kernel", "", ["kernel"]), ("storage", "", []), ("watchdog", "", []), ("display", "", []), ("io", "", []), ("memoryDisk", "recovery", ["PitayaMemoryDisk"]), ("keys", "", ["PitayaSecrets"]),
        ("setup", "everyday", ["PitayaSetup", "PitayaSetupScript", "PitayaSetupFormat"]), ("graphics", "", []), ("bootLoader", "", ["planckBoot"]), ("deviceTree", "", []), ("utilities", "", ["Pi Settings", "Commands", "CommandSums"]),
    ]
    /// Of this chip, as it was tried.
    private static let neededOf: [String: [String: Set<String>]] = ["BCM2712": [
        "storage": ["BroadcomBCM2712PCIe", "BroadcomBCM2712NVMe", "NVMeStubs"], "watchdog": ["BroadcomBCM2712Watchdog"], "display": ["BroadcomBCM2712Display", "BroadcomBCM2712Mailbox", "BroadcomBCM2712Clocks", "BroadcomBCM2712GPIO"],
        "io": ["RP1", "RP1XHCI", "RP1Ethernet", "RP1Fan"], "graphics": ["BroadcomV3D71", "BroadcomV3D71MTLDriver"],
    ]]
    /// What Raspberry Pi's own firmware wants beside our loader, by chip. `InstallerBuild` looks for the same.
    private static let firmwareOf: [String: Set<String>] = ["BCM2712": ["bcm2712-rpi-5-b.dtb", "overlays/overlay_map.dtb", "overlays/bcm2712d0.dtbo", "overlays/vc4-kms-v3d-pi5.dtbo", "overlays/nospi10.dtbo"]]
    /// These are there only for people who want them, and hang on just this choice.
    private static let choices = ["settings": "nvram=partition", "video": "video=on", "wireless": "wireless=on", "card": "card=on", "header": "header=on"], cardDriver = "BroadcomBCM2712SDHCI"

    /// Apple's own guards. Without one of them macOS would let through what a Mac stops, and no option says so.
    private static let guards: Set = ["com.apple.driver.AppleMobileFileIntegrity", "com.apple.kext.CoreTrust", "com.apple.security.sandbox", "com.apple.security.quarantine", "com.apple.AppleSystemPolicy", "com.apple.iokit.EndpointSecurity"]
    private static let clocks: Set = ["com.apple.iokit.IOTimeSyncFamily", "com.apple.plugin.IOgPTPPlugin"]
    /// What these starts can't do without.
    private static let words: [String: Set<String>] = [
        "recovery": ["amfi_get_out_of_my_way=1", "amfi_allow_any_signature=1", "-wdt-no-iokit", "wdt=-1"], "update": ["amfi_get_out_of_my_way=1", "amfi_allow_any_signature=1", "-wdt-no-iokit", "wdt=-1", "-restore", "rd=md0"],
        "firstStart": ["amfi_get_out_of_my_way=1", "amfi_allow_any_signature=1"],
    ]

    static func problems(in folder: URL) -> [String] { problems(in: ListsSum(folder)) }

    static func problems(in lists: ListsSum) -> [String] {
        // Without its files there is nothing to look at
        guard lists.release["schema"].whole == Int64(ReleaseFile.schema) else { return lists.wrong }
        var wrong = lists.wrong
        func twice(_ what: String, _ names: [String]) { for name in Set(names) where names.count(where: { $0 == name }) > 1 { wrong.append("\(what): \(name) is there twice.") } }
        func named(_ what: String, _ names: [String]) { for name in names where name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._-]*/) == nil { wrong.append("\(what): “\(name)” is no name.") } }

        let release = lists.release, boards = release["boards"].list, systems = release["macOS"].list
        twice("release.json", boards.map { $0["identifier"].text })
        twice("release.json", boards.map { $0["id"].text })
        twice("release.json", systems.map { $0["build"].text })
        twice("release.json", systems.map { $0["version"].text })
        if !lists.sums.contains(where: { ["tested", "experimental"].contains($0.total["status"].text) }) { wrong.append("release.json: no board can be built with any macOS.") }
        if release["release"].text.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) == nil { wrong.append("release.json: the release is no number.") }
        if [release["name"], release["release"], release["status"]].contains(where: \.text.isEmpty) { wrong.append("release.json: its name, its release or its status is missing.") }
        for board in boards {
            named("release.json", [board["id"].text, board["manufacturer"].text])
            if [board["name"], board["picture"], board["identifier"]].contains(where: \.text.isEmpty) { wrong.append("\(board["id"].text): no name, no picture or no identifier.") }
            // It goes into the name of a file
            if board["name"].text.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 .+-]*/) == nil { wrong.append("\(board["id"].text): a name that can’t be a file’s.") }
            if !board.has("file"), board.has("macOS") { wrong.append("\(board["id"].text): it goes with a macOS, but has no file.") }
        }

        for entry in systems {
            let name = entry["file"].text, build = entry["build"].text, data = lists.macOS[build] ?? .null, projects = data["projects"].list, names = projects.map { $0["name"].text }, parts = projects.flatMap { $0["builds"].strings }
            if !lists.sums.contains(where: { $0.build == build }) { wrong.append("\(name): no board goes with it.") }
            if data["version"] != entry["version"] || data["build"] != entry["build"] || ListsSum.numbers(data["version"].text) == nil { wrong.append("\(name): another version or build than release.json says.") }
            twice(name, names)
            twice(name, parts)
            named(name, names + parts)

            let needs = data["requirements"].list
            twice(name, needs.map { $0["id"].text })
            if !Set(needs.map { $0["id"].text }).isSuperset(of: ["xcode", "kernelDebugKit", "macOS"]) { wrong.append("\(name): it doesn’t say that Xcode, the debug kit and macOS are needed.") }
            for need in needs where ["xcode", "kernelDebugKit", "macOS"].contains(need["id"].text) && (need["needed"].text != "always" || need.has("status")) { wrong.append("\(name): \(need["id"].text) is always needed.") }
            for need in needs {
                let id = need["id"].text, uses = Set(need["for"].strings), address = need.has("address") ? need["address"].text : pages[0]
                if need["status"].text != "planned" { for who in need["needed"].strings where !names.contains(who) { wrong.append("\(name): \(id) is needed by \(who), which is no project here.") } }
                if uses.isEmpty || !uses.isSubset(of: ["install", "update"]) || need["bytes"].whole ?? 0 <= 0 || !pages.contains(where: address.hasPrefix) { wrong.append("\(name): \(id) doesn’t say for what it is, or its room, or has an address that isn’t allowed.") }
                if !Set(need["packages"].strings).isSubset(of: packages) { wrong.append("\(name): \(id): packages that this app doesn’t know.") }
            }

            let groups = data["appleKexts"].object, general = groups.values.filter { !$0.has("with") && !$0.has("only") && !$0.has("status") || $0["status"].text == "tested" && !$0.has("with") && !$0.has("only") }
            if !guards.isSubset(of: general.flatMap { $0["identifiers"].strings }) || groups.values.flatMap({ $0["leaveOut"].list }).contains(where: { guards.contains($0["identifier"].text) }) { wrong.append("\(name): one of Apple’s own guards is missing among the kexts.") }
            // From macOS 27 on, WindowServer asks a service that waits for these without a limit. Without them, whatever is chosen, the screen stays dark
            if let major = ListsSum.numbers(data["version"].text)?.first, major >= 27, !clocks.isSubset(of: general.flatMap { $0["identifiers"].strings }) { wrong.append("\(name): WindowServer would wait for ever without \(clocks.sorted().formatted()) for every start.") }
            if groups.values.contains(where: { $0["status"].text == "planned" }) { wrong.append("\(name): a group of Apple’s kexts is only planned.") }
            if !groups.values.contains(where: { !$0.has("with") && !$0.has("only") && !$0["identifiers"].list.isEmpty }) { wrong.append("\(name): no kexts of Apple’s for every start.") }
            for (which, group) in groups.sorted(by: { $0.key < $1.key }) {
                let identifiers = group["identifiers"].strings
                twice("\(name): \(which)", identifiers)
                if group.has("with"), !names.contains(group["with"].text) { wrong.append("\(name): \(which): with \(group["with"].text), which is no project here.") }
                if group.has("only"), MacOSFile.KernelPart(rawValue: group["only"].text) == nil { wrong.append("\(name): \(which): only \(group["only"].text).") }
                for out in group["leaveOut"].list {
                    if !parts.contains(out["with"].text) || out["why"].text.isEmpty { wrong.append("\(name): \(which): \(out["identifier"].text) is left out without a part of ours or a reason.") }
                    if identifiers.contains(out["identifier"].text) { wrong.append("\(name): \(which): \(out["identifier"].text) is listed and left out.") }
                }
                for identifier in identifiers where identifier.wholeMatch(of: /com\.apple\.[A-Za-z0-9._-]+/) == nil || identifier == "com.apple.kernel" { wrong.append("\(name): \(which): \(identifier) is no identifier of Apple’s.") }
            }

            for (stage, needed) in words.sorted(by: { $0.key < $1.key }) {
                let there = data["bootArguments"]["arguments"].list.filter { $0["needed"] == .bool(true) && !$0.has("option") && !$0.has("with") && (!$0.has("stages") || $0["stages"].strings.contains(stage)) }.map { $0["value"].text }
                if !needed.isSubset(of: there) { wrong.append("\(name): the start \(stage) misses \(needed.subtracting(there).sorted().formatted()).") }
            }
            twice("\(name): start arguments", data["bootArguments"]["arguments"].list.map { $0["value"].text })
            for argument in data["bootArguments"]["arguments"].list {
                if argument["needed"] != .bool(true), !argument.has("option") { wrong.append("\(name): the start argument \(argument["value"].text) is neither needed nor hangs on an option.") }
                let value = argument["value"].text, stages = argument["stages"].strings
                if argument["why"].text.isEmpty || !argument["needed"].isBool || !Set(stages).isSubset(of: StartStage.allCases.map { "\($0)" }) || argument.has("stages") && stages.isEmpty || value.wholeMatch(of: /[-A-Za-z0-9_.=]+/) == nil {
                    wrong.append("\(name): the start argument \(value) has no reason, or a stage that isn’t there.")
                }
                if argument.has("with"), !parts.contains(argument["with"].text) { wrong.append("\(name): the start argument \(value) is with \(argument["with"].text), which nothing builds.") }
                let word = value.drop { $0 == "-" }
                if word.prefixMatch(of: /v3d|hevc|iommu|bcm2712|bcm2835|rp1|pitaya|planck/) != nil { wrong.append("\(name): the start argument \(value) is for trials.") }
                if word.prefixMatch(of: /amfi|cs_/) != nil, argument["lowersProtection"] != .bool(true) || !argument.has("stages") || stages.contains("macOS") { wrong.append("\(name): the start argument \(value) takes macOS’s check of programs away.") }
            }

            // Each part lies under its own name among the built ones, so two of one name would be one
            twice(name, projects.flatMap { $0["products"].object.values.map { ($0.text as NSString).lastPathComponent } })
            if !(100_000_000_000...1_000_000_000_000).contains(data["minimumDriveBytes"].whole ?? 0) { wrong.append("\(name): the smallest drive has no sensible size.") }

            for project in projects {
                let own = project["name"].text, builds = project["builds"].strings, products = project["products"].object
                if release["status"].text != "draft" || project.has("url") || project.has("commit") {
                    if project["commit"].text.wholeMatch(of: /[0-9a-f]{40}/) == nil { wrong.append("\(name): \(own): no whole commit.") }
                    if project["url"].text != "https://github.com/pitayaOS/\(own).git" { wrong.append("\(name): \(own): another address than its own.") }
                }
                if !builds.isEmpty, !project.has("steps"), project["maker"].text != "loader" { wrong.append("\(name): \(own): nothing says how it is built.") }
                if project.has("steps"), project["steps"].list.isEmpty || Set(products.keys) != Set(builds) { wrong.append("\(name): \(own): products and builds don’t name the same parts, or there are no steps.") }
                if products.values.contains(where: { !Distribution.isInside($0.text) || $0.text.contains("..") }) { wrong.append("\(name): \(own): a product outside of the project’s folder.") }
                if project.has("installs") { wrong.append("\(name): \(own) installs something by itself.") }
                if project.has("patches") { wrong.append("\(name): \(own): a change that its sources don’t have.") }
                if project.has("maker"), project["maker"].text != "loader" || own != "planckBoot" { wrong.append("\(name): \(own): maker \(project["maker"].text).") }
                for used in project["uses"].strings where !parts.contains(used) { wrong.append("\(name): \(own) uses \(used), which nothing here builds.") }
            }
            // A part that no board uses has been lost on the way: by a range, or by a letter
            for part in Set(parts).subtracting(lists.sums.filter { $0.build == build }.flatMap(\.parts)).sorted() { wrong.append("macOS \(build): \(part) is built, and no board has a use for it.") }
        }

        for sum in lists.sums {
            let system = lists.macOS[sum.build] ?? .null, name = "\(sum.board) with macOS \(system["version"].text)", built = Set(system["projects"].list.flatMap { $0["builds"].strings })
            let components = sum.components, options = Dictionary(sum.options.map { ($0["id"].text, $0) }) { first, _ in first }, chip = sum.total["chip"].text
            func canBe(_ choice: String, planned: Bool = true) -> Bool {
                let words = choice.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                return words.count == 2 && options[words[0]].map { values($0, planned: planned).contains(words[1]) } == true
            }
            if !statuses.contains(sum.total["status"].text) { wrong.append("\(name): status \(sum.total["status"].short).") }
            named(name, (components + sum.options).map { $0["id"].text })
            for thing in components + sum.options where thing["title"].text.isEmpty || thing["detail"].text.isEmpty { wrong.append("\(name): \(thing["id"].text) has no title or no detail.") }

            // What has to be there, by what it is and not only by its name
            for want in needed {
                let them = components.filter { $0["id"].text == want.id }, parts = want.parts.isEmpty ? neededOf[chip]?[want.id] ?? [] : want.parts
                if them.count != 1 || them[0]["needed"].text != "always" || them[0]["only"].text != want.only || them[0]["builds"].list.isEmpty || !parts.isSubset(of: them[0]["builds"].strings) { wrong.append("\(name): \(want.id) isn’t there for everybody, with all of its parts.") }
            }
            if neededOf[chip] == nil { wrong.append("\(name): nobody knows what the chip \(chip) can’t do without.") }
            for (id, choice) in choices { if let component = components.first(where: { $0["id"].text == id }), component["option"].text != choice { wrong.append("\(name): \(id) doesn’t hang on \(choice).") } }
            if components.contains(where: { ["settings", "wireless"].contains($0["id"].text) && $0.has("only") || $0["id"].text == "wireless" && $0["firmware"]["files"].list.count != 4 }) { wrong.append("\(name): the settings’ driver or the radio isn’t there for every start, or misses its files.") }
            // macOS can erase the card that starts the board
            if components.contains(where: { ListsSum.parts(of: $0).contains(cardDriver) && $0["option"].text != choices["card"] }) { wrong.append("\(name): the card’s driver is there for people who didn’t ask for it.") }
            if StageTrees.parts(among: components.first { $0["id"].text == "deviceTree" }?["builds"].strings ?? []) == nil { wrong.append("\(name): not one device tree for each start.") }
            if !canBe("nvram=partition", planned: false) || options["nvram"]?["default"].text != "partition" || !components.contains(where: { $0["id"].text == "settings" && $0["option"].text == "nvram=partition" && $0["builds"].strings.contains("PitayaNOR") }) {
                wrong.append("\(name): macOS’s settings have no place on the drive.")
            }
            let firmware = sum.total["boardFirmware"], files = firmware["files"].list
            if files.isEmpty || firmware["from"].text.wholeMatch(of: /https:\/\/raw\.githubusercontent\.com\/raspberrypi\/firmware\/[0-9a-f]{40}\/boot\//) == nil { wrong.append("\(name): the board’s firmware has no files, or they aren’t from one commit of Raspberry Pi’s own repository.") }
            if files.contains(where: { $0["path"].text.wholeMatch(of: /[A-Za-z0-9._\/-]+/) == nil || !Distribution.isInside($0["path"].text) || $0["sha256"].text.wholeMatch(of: /[0-9a-f]{64}/) == nil }) { wrong.append("\(name): a file of the board’s firmware has no proper path or checksum.") }
            twice(name, files.map { $0["path"].text })
            if let all = firmwareOf[chip], !all.isSubset(of: files.map { $0["path"].text }) { wrong.append("\(name): the board’s firmware misses files.") }

            for component in components {
                let own = "\(name): \(component["id"].text)", parts = ListsSum.parts(of: component), chosenBy = component["chosenBy"].text
                for part in parts where !built.contains(part) { wrong.append("\(own) needs \(part), which nothing builds for macOS \(system["version"].text).") }
                if component.has("only"), MacOSFile.KernelPart(rawValue: component["only"].text) == nil { wrong.append("\(own): only \(component["only"].text).") }
                if !["always", "option"].contains(component["needed"].text) || (component["needed"].text == "option") != component.has("option") { wrong.append("\(own): whether it is needed isn’t said.") }
                if component.has("option"), !canBe(component["option"].text) { wrong.append("\(own): no option \(component["option"].text).") }
                if component.has("chosenBy") && options[chosenBy] == nil || !Set(component["oneOf"].object.keys).isSubset(of: options[chosenBy].map { values($0) } ?? []) { wrong.append("\(own): no option \(chosenBy), or not with these values.") }
                if parts.contains("PitayaSecrets"), !warns(component) { wrong.append("\(own) builds PitayaSecrets and warns of nothing.") }
                // They would go to macOS itself, and none of our drivers needs any
                if component.has("bootArguments") || component.has("advisedBootArguments") { wrong.append("\(own) has start arguments of its own.") }
                if component.has("firmware") {
                    let firmware = component["firmware"], packages = firmware["packages"].list
                    if firmware.has("license"), !firmware["license"].text.hasPrefix(licenses) { wrong.append("\(own): the license is at an address that isn’t allowed.") }
                    if packages.contains(where: { !$0["url"].text.hasPrefix(radio) || $0["sha256"].text.wholeMatch(of: /[0-9a-f]{64}/) == nil || $0["bytes"].whole == nil }) { wrong.append("\(own): a package that isn’t from Raspberry Pi’s own server, or without a checksum.") }
                    if !Set(firmware["files"].strings).isSubset(of: packages.flatMap { $0["files"].object.keys }) { wrong.append("\(own): a file that no package has.") }
                }
            }
            if components.flatMap({ $0["builds"].strings }).count(where: { $0.hasPrefix("kernel") }) != 1 { wrong.append("\(name): not one kernel.") }
            if !components.contains(where: { $0["id"].text == "deviceTree" && warns($0) }) { wrong.append("\(name): nobody is warned that the kernel and the drivers aren’t signed by Apple.") }

            var before = Set<String>()
            for option in sum.options {
                let own = "\(name): \(option["id"].text)", standard = option["default"].text
                // It would be shown with one value and used with another
                if option.has("status"), option["status"].text != "tested" { wrong.append("\(own): an option that can’t be chosen yet.") }
                if ([option] + option["values"].list).contains(where: { $0["detail"].text.unicodeScalars.count > 64 }) { wrong.append("\(own): a detail of more than 64 characters.") }
                named(name, values(option))
                twice(own, values(option))
                switch option["type"].text {
                case "toggle", "choice": if !values(option, planned: false).contains(standard) { wrong.append("\(own): the default \(standard) can’t be chosen.") }
                case "hex": if !option.has("default") || standard.wholeMatch(of: /[0-9a-fA-F]*/) == nil || Int64(standard.count) > option["maxDigits"].whole ?? 0 { wrong.append("\(own): the default is no such number.") }
                default: wrong.append("\(own): type \(option["type"].text).")
                }
                // Only options before this one are looked at
                for conflict in option["conflicts"].list where !before.contains(conflict["option"].text) || !canBe("\(conflict["option"].text)=\(conflict["value"].text)") || conflict["reason"].text.isEmpty {
                    wrong.append("\(own): a conflict with \(conflict["option"].text)=\(conflict["value"].text), which isn’t there, comes later or has no reason.")
                }
                before.insert(option["id"].text)
            }
            if let card = options["card"], card["default"].text != "off" { wrong.append("\(name): whoever didn’t ask for the card slot must not have it.") }
            for argument in system["bootArguments"]["arguments"].list where argument.has("option") && !canBe(argument["option"].text) { wrong.append("\(name): the start argument \(argument["value"].text) waits for \(argument["option"].text), which can’t be chosen.") }

            let missing = sum.total["missing"].list
            twice(name, missing.map { $0["id"].text })
            if missing.contains(where: { !$0["blocks"].isBool || $0["what"].text.isEmpty }) { wrong.append("\(name): something is missing, and nothing says what, or whether it blocks a build.") }
            if !Set(missing.map { $0["id"].text }).isSuperset(of: ["passwordPage", "update"]) { wrong.append("\(name): nobody is told of FileVault’s page or of macOS’s updates.") }
            if sum.total["tested"].text.isEmpty { wrong.append("\(name): nothing says on which kind of it this was tried.") }
        }
        return wrong
    }

    /// A sentence, not a space that stands for one.
    static func warns(_ component: JSON) -> Bool { component["lowersProtection"].text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count >= 40 }

    /// What an option can be set to.
    static func values(_ option: JSON, planned: Bool = true) -> [String] {
        option["type"].text == "toggle" ? ["on", "off"] : option["values"].list.filter { planned || $0["status"].text != "planned" }.map { $0["value"].text }
    }

    // MARK: What the app knows

    /// What the app has to know already, as nobody could judge it from a list.
    /// Commands run on this Mac. Start arguments reach the kernel. And that a file comes from Raspberry Pi's address with the checksum of the same list proves nothing: GitHub gives out strangers' files there, too.
    struct Known: Sendable {
        private(set) var things: Set<JSON> = []
        /// Parts whose component says how they make a board less safe than a Mac. Their components' names don't matter.
        private(set) var warned: Set<String> = []
        /// Parts that are built without such a sentence.
        private(set) var silent: Set<String> = []

        init(_ lists: ListsSum) {
            for system in lists.macOS.values {
                for project in system["projects"].list { things.insert(.list([.text("steps"), project["name"], project["steps"], project["maker"], project["products"], project["uses"]])) }
                for argument in system["bootArguments"]["arguments"].list {
                    let stages = argument.has("stages") ? argument["stages"].list : StartStage.allCases.map { .text("\($0)") }
                    for stage in stages { things.insert(.list([.text("argument"), argument["value"], stage, argument["option"], argument["with"], argument["needed"]])) }
                }
            }
            for system in lists.macOS.values {
                for (name, group) in system["appleKexts"].object {
                    things.insert(.list([.text("group"), .text(name), group["with"], group["only"], group["status"]]))
                }
            }
            for sum in lists.sums {
                things.insert(.list([.text("chip"), sum.total["chip"]]))
                for file in sum.total["boardFirmware"]["files"].list { things.insert(.list([.text("board"), sum.total["boardFirmware"]["from"], file])) }
                for component in sum.components {
                    // By which it is built, or not: with another choice, for another start, or with other parts it would do something else than it says
                    things.insert(.list([.text("component"), component["id"], component["needed"], component["option"], component["only"], .list(component["builds"].strings.sorted().map(JSON.text)), component["oneOf"], component["chosenBy"], component["firmware"]["files"], component["firmware"]["path"]]))
                    for package in component["firmware"]["packages"].list { things.insert(.list([.text("radio"), package])) }
                    let parts = ListsSum.parts(of: component)
                    if ListsCheck.warns(component) { warned.formUnion(parts) } else { silent.formUnion(parts) }
                }
            }
            silent.subtract(warned)
        }

        /// What these lists have that the app doesn't know, and which parts lost their warning.
        func strangers(in new: Known) -> [String] { new.things.subtracting(things).map(\.short).sorted() + warned.intersection(new.silent).sorted().map { "no warning for \($0)" } }
    }
}

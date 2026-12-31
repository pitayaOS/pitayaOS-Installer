import Foundation

/// The device trees for the starts of an installation. The project DeviceTrees has one for each, with placeholders for what isn't known there; macOS's own is also for the first start.
/// Here they get what is the same for every board. For what belongs to one board or one drive they get rooms of zeros, which the loader fills in at every start.
/// The rules are those of pack.py, planckBoot's own program for it.
nonisolated struct StageTrees: Sendable {
    /// Places in memory that the loader fills: Apple's lists of trusted programs, and the drive's local policy. At `nothing` lies a page of zeros.
    struct Rooms: Hashable, Sendable {
        let trustedPrograms: Range<Int>
        let policy: Range<Int>
        let nothing: Int
    }

    let trees: [StartStage: DeviceTree]
    let rooms: Rooms
    /// The kernel sets the clock to it if the board's own has no time.
    let time: Date
    /// RP1 has two, with half of the USB ports each. False leaves out the second one: some boards have Linux on a stick there.
    var bothUSBControllers = true
    /// Whether macOS has the driver for the board's slot for SD cards. Recovery and the installer never see a card.
    var hasCardSlot = false
    /// The number of PitayaSetup's job. Once macOS's settings say that it is done, the loader closes the folders that macOS protects. Nil: they stay open.
    var setupNumber: Int? = nil

    /// The full version of the macOS that is installed, such as 25.7.450.0.0,0. Apple's start page compares it with that of a system before it starts it. Nil: a click there does nothing.
    var macOSVersion: String? = nil

    /// Whether macOS's kernel collection knows the volume for FileVault's password page.
    var hasPasswordPage = false

    /// Whether the kernel goes on with the progress bar that the loader has begun.
    var hasProgressMeter = false

    /// Whether macOS's display driver takes over a mode that the loader has set.
    var hasEarlyPicture = false
    /// Whether the loader knows of a start in text, without a desktop. One that doesn't gets the tree that it always had.
    var hasTextStart = false

    /// In the node chosen, and the same in macOS's settings.
    static let setupName = "pitaya-setup"

    /// The trees that lie in the image, in the loader's order, and the parts that they are made from.
    static let stages: [StartStage] = [.recovery, .update, .macOS]
    private static let endings: [StartStage: String] = [.recovery: "-macos-recovery.adt", .update: "-macos-update.adt", .macOS: "-macos.adt"]

    /// Which of a board's parts is the tree for which start: each board has its own, and only their endings are the same. Nil unless there is just one for each.
    static func parts(among names: some Sequence<String>) -> [StartStage: String]? {
        let found = endings.mapValues { ending in names.filter { $0.hasSuffix(ending) } }
        return found.values.allSatisfy { $0.count == 1 } ? found.mapValues { $0[0] } : nil
    }

    /// What the loader fills in at every start, and how many bytes it needs for that.
    private static let always = [("chosen/dram-size", 8), ("chosen/random-seed", 256), ("chosen/nvram-proxy-data", 0x10000), ("chosen/nvram-current-bank", 4), ("chosen/unique-chip-id", 8), ("arm-io/rp1/ethernet/local-mac-address", 6), ("serial-number", 32)]
    private static let approved = [("chosen/boot-nonce", 8), ("chosen/boot-manifest-hash", 48), ("chosen/secure-boot-hashes/sfr-manifest-hash", 48)]
    private static let installed = [("chosen/apfs-preboot-uuid", 37), ("chosen/boot-objects-path", 140), ("chosen/root-snapshot-name", 85), ("chosen/secure-boot-hashes/system-volume-auth-blob", 208), ("chosen/secure-boot-hashes/base-system-volume-auth-blob", 208)]
        + [("lp-nsih", 48), ("lp-lpnh", 48), ("lp-rpnh", 48), ("lp-spih", 48), ("lp-stng", 8), ("lp-smb0", 4), ("lp-smb1", 4), ("lp-smb2", 4), ("lp-hrlp", 1)].map { ("chosen/asmb/\($0.0)", $0.1) }
    /// Only if the tree has the partition that can stand in for the flash chip. The loader fills this in, or takes the node out, as its settings file says.
    private static let store = [("memory", 16), ("drive-serial", 40), ("disk-uuid", 16), ("partition-uuid", 16), ("partition-start", 8), ("partition-size", 8), ("store-id", 16), ("layout-version", 4), ("state", 4), ("reason", 128)]
    static let storeNode = "pitaya-nor"
    /// Only if the tree has the radio chip.
    private static let radio = [("arm-io/cyw43455", [("local-mac-address", 6), ("firmware", 48)]), ("arm-io/bluetooth", [("local-bd-address", 6), ("firmware", 16)])]

    func tree(for stage: StartStage) throws -> DeviceTree {
        let isRecovery = stage == .recovery, isUpdate = stage == .update, isMacOS = !isRecovery && !isUpdate
        guard var tree = trees[isMacOS ? .macOS : stage] else { throw DeviceTree.Failure(errorDescription: "There is no device tree for this start: \(stage).") }
        if !bothUSBControllers { tree.removeNode("arm-io/rp1/usb1") }
        if isMacOS, hasCardSlot {
            guard let slot = tree.node(Self.cardSlot) else { throw DeviceTree.Failure(errorDescription: "The device tree doesn’t have the slot for SD cards.") }
            // These are for tests with one certain card
            if let test = ["write-range", "only-card", "modes"].first(where: { slot[$0] != nil }) { throw DeviceTree.Failure(errorDescription: "The device tree’s slot for SD cards has “\(test)”, which is only for tests.") }
            try tree.change(Self.cardSlot) { $0.set("cards", Data("all".utf8) + [0]) }
        } else {
            tree.removeNode(Self.cardSlot)
        }
        // The loader may only light the monitor's best mode if the tree has room to say so. A driver that doesn't know the word would stay in that one mode, and nobody could plug in another monitor
        if tree.node(Self.screen)?[Self.earlyPicture] != nil {
            try tree.change(Self.screen) { if isMacOS, hasEarlyPicture { $0.set(Self.earlyPicture, Data(count: 164)) } else { $0.remove(Self.earlyPicture) } }
        }
        // Nobody plays films or music in Recovery or while the installer works
        if !isMacOS { for path in ["arm-io/hevc", "arm-io/iommu-codec", "sound", "chosen/boot-object-manifests"] { tree.removeNode(path) } }

        for (path, size) in Self.always { try tree.put(Data(count: size), at: path) }
        // These may have a value already that is right for the stage
        for (path, size) in (isRecovery ? [] : Self.approved) + (isMacOS ? Self.installed : []) where try tree.waits(for: path, size) { try tree.put(Data(count: size), at: path) }
        for (path, properties) in Self.radio where tree.node(path) != nil { for (name, size) in properties { try tree.put(Data(count: size), at: "\(path)/\(name)") } }
        let hasStore = tree.node(Self.storeNode) != nil
        if hasStore { for (name, size) in Self.store { try tree.put(Data(count: size), at: "\(Self.storeNode)/\(name)") } }
        for (name, size) in [("pitaya-nor-owner", 16), ("nor-choice", 128)] where tree.node("chosen")?[name] != nil || (hasStore && name == "pitaya-nor-owner") { try tree.put(Data(count: size), at: "chosen/\(name)") }
        try tree.put(Self.longs(max(0, Int(exactly: time.timeIntervalSince1970.rounded(.down)) ?? 0)), at: "chosen/utc-time")
        try tree.put(Self.longs(StartImage.panicLogStart, StartImage.memoryStart - StartImage.panicLogStart), at: "pram/reg")
        if isUpdate { try tree.change("chosen") { $0.remove("boot-uuid") } } else { try tree.put(Data(count: 37), at: "chosen/boot-uuid") }

        // Each only where that start has it: Recovery's disk, the second stage's disk in memory, macOS's lists and policy
        for (name, value) in [("PiDisk", isRecovery ? Data(count: 16) : nil), ("RAMDisk", isUpdate ? Data(count: 16) : nil), ("TrustCache", isMacOS ? Self.longs(rooms.trustedPrograms.lowerBound, rooms.trustedPrograms.count) : nil)] {
            if let value { try tree.put(value, at: "chosen/memory-map/\(name)") } else { try tree.change("chosen/memory-map") { $0.remove(name) } }
        }
        // No list yet, but only with this entry the kernel takes later ones that Apple has signed. It reads the place even though the length is 0
        if isRecovery { try tree.change("chosen/memory-map") { $0.set("TrustCache", Self.longs(rooms.nothing, 0)) } }
        // The loader says where it lies, or takes this out. Behind all others
        try tree.change("chosen/memory-map") { map in
            map.remove(PasswordPage.name)
            if isMacOS, hasPasswordPage { map.set(PasswordPage.name, Data(count: 16)) }
        }
        if isMacOS {
            try tree.put(Self.longs(rooms.policy.lowerBound, rooms.policy.count), at: "chosen/boot-object-manifests/lpol")
            try tree.change("chosen/boot-object-manifests") { $0.remove("ibot") }
        }

        // The loader writes the letter of the chip's version over the question mark. If it can't, the driver for the pins stays off: the pins of the two differ
        if tree.node("arm-io/gpio") != nil, try tree.waits(for: "arm-io/gpio/pin-layout", 3) { try tree.put(Data("?0\0".utf8), at: "arm-io/gpio/pin-layout") }
        // Nobody knows it here, and it need not be there
        if tree.node("arm-io/firmware")?.properties.contains(where: { $0.name == "supply-milliamps" && $0.isPlaceholder }) == true { try tree.change("arm-io/firmware") { $0.remove("supply-milliamps") } }

        guard tree.node("cpus")?.children.map(\.name) == (0..<4).map({ "cpu\($0)" }) else { throw DeviceTree.Failure(errorDescription: "The device tree hasn’t the four processors of the board.") }
        for number in 0..<4 {
            let path = "cpus/cpu\(number)"
            try tree.put(Self.longs(StartImage.loaderStart + 0x30), at: "\(path)/psci-entry-addr")
            // Not the chip's 54 MHz: the program in front of the loader sets the counter to this
            for name in ["timebase-frequency", "fixed-frequency"] {
                guard let value = tree.node(path)?[name], [Self.words(24_000_000), Self.words(54_000_000)].contains(value) else { throw DeviceTree.Failure(errorDescription: "The device tree has another clock in “\(path)/\(name)” than the board.") }
                try tree.put(Self.words(24_000_000), at: "\(path)/\(name)")
            }
        }
        // For what the board's own firmware says about its start
        try tree.change("chosen") { $0.children.append(DeviceTree(name: "bootloader", [("room", Data(count: 480))])) }
        if let macOSVersion {
            if tree.node("chosen/manifest-properties") == nil { try tree.change("chosen") { $0.children.append(DeviceTree(name: "manifest-properties")) } }
            try tree.change("chosen/manifest-properties") { node in
                node.remove("love")
                node.set("love", Data(macOSVersion.utf8) + [0])
            }
        }
        // The loader writes the real numbers. A start behind the end counts for nothing: with a loader that doesn't know them the kernel draws its own bar, as always
        try tree.change("chosen") { node in
            for name in Self.meterNames { node.remove(name) }
            if hasProgressMeter { for (name, value) in zip(Self.meterNames, [UInt32.max, 0]) { node.set(name, Self.words(value)) } }
        }
        // The loader writes 1 there if somebody chose to start without a desktop, or takes it out
        try tree.change("chosen") { node in
            for name in ["pitaya-text", Self.textStart] { node.remove(name) }
            if isMacOS { node.set("pitaya-text", Self.words(0)) }
            if isMacOS, hasTextStart { node.set(Self.textStart, Self.words(0)) }
        }
        try tree.change("chosen") { $0.remove(Self.setupName) }
        if isMacOS, let number = setupNumber.flatMap({ UInt32(exactly: $0) }) { try tree.change("chosen") { $0.set(Self.setupName, Self.words(number)) } }
        try Self.check(tree)
        return tree
    }

    static let cardSlot = "arm-io/sdhci"
    static let screen = "arm-io/screen", earlyPicture = "early-picture", textStart = "text-start"
    static let meterNames = ["progress-meter-start", "progress-meter-end"]

    /// An installation begins with one of the trees and goes on with the others: so all have the partition for the settings, or none.
    static func checkStore(in trees: [StartStage: DeviceTree], isNeeded: Bool) throws {
        let having = trees.values.count { $0.node(storeNode) != nil }
        guard having == 0 || having == trees.count else { throw DeviceTree.Failure(errorDescription: "Only some of the device trees know the partition for the settings.") }
        guard having > 0 || !isNeeded else { throw DeviceTree.Failure(errorDescription: "The device trees don’t know the partition for the settings. Choose newer ones under “Versions…”, or the flash chip.") }
    }

    /// The node vram is memory for pictures. The loader has to find a free place for it and to keep the kernel away from there. One that doesn't know the node leaves the address 0 in it:
    /// macOS then uses memory that belongs to something else, and data can be destroyed. Nothing on the board would notice.
    static func checkPictureMemory(in trees: [StartStage: DeviceTree], loader: Data) throws {
        for (stage, tree) in trees {
            guard let node = tree.node("vram") else { continue }
            guard stage == .macOS, let place = node["reg"], place.count == 12, place.prefix(8).allSatisfy({ $0 == 0 }) else { throw DeviceTree.Failure(errorDescription: "The device tree names memory for pictures in a way that this app doesn’t know.") }
            guard loader.range(of: Data("[board] vram at ".utf8)) != nil else { throw DeviceTree.Failure(errorDescription: "The device tree wants memory for pictures, and this version of planckBoot doesn’t provide it. Data could be destroyed. Choose a newer planckBoot under “Versions…”.") }
        }
    }

    /// What belongs to one board has to be zero wherever it stands, and the loader needs a room of the right size for it.
    static func check(_ tree: DeviceTree) throws {
        let everything = tree.everything
        let own: Set = ["serial-number", "unique-chip-id", "local-mac-address", "local-bd-address", "random-seed", "nvram-proxy-data", "dram-size"]
        for (path, property) in everything {
            guard !property.isPlaceholder else { throw DeviceTree.Failure(errorDescription: "The device tree isn’t complete: “\(path)” has no value yet.") }
            guard !own.contains(property.name) || property.value.allSatisfy({ $0 == 0 }) else { throw DeviceTree.Failure(errorDescription: "The device tree has a number in “\(path)” that belongs to one board. It must be left empty.") }
        }
        for (path, size) in always + [("chosen/dram-base", 8)] {
            guard everything.first(where: { $0.path == path })?.property.value.count == size else { throw DeviceTree.Failure(errorDescription: "The device tree has no room of \(size) bytes for “\(path)”.") }
        }
    }

    private static func words(_ values: UInt32...) -> Data { values.withUnsafeBytes { Data($0) } }
    private static func longs(_ values: Int...) -> Data { values.withUnsafeBytes { Data($0) } }
}

private nonisolated extension DeviceTree {
    private static func parts(_ path: String) -> (node: String, name: String) { ((path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent) }

    /// Whether a value is still missing there. A placeholder says at its end how many bytes it stands for: loader/dram-size/0x8.
    func waits(for path: String, _ size: Int) throws -> Bool {
        let (node, name) = Self.parts(path)
        guard let property = self.node(node)?.properties.first(where: { $0.name == name }) else { throw Failure(errorDescription: "The device tree has no “\(path)”.") }
        var count = property.value.count
        if property.isPlaceholder {
            let text = String(decoding: property.value.prefix { $0 != 0 }, as: UTF8.self)
            count = text.firstMatch(of: /\/0x([0-9A-Fa-f]+)$/).flatMap { Int($0.1, radix: 16) } ?? 0
        }
        guard count == size else { throw Failure(errorDescription: "The device tree has room for \(count) bytes in “\(path)”, and \(size) are needed.") }
        return property.isPlaceholder
    }

    /// Another value of the same length, also for a placeholder. A board's own number is never overwritten in silence: a tree for every board has none.
    mutating func put(_ value: Data, at path: String) throws {
        let (node, name) = Self.parts(path), isOpen = try waits(for: path, value.count)
        if !isOpen, ["serial-number", "local-mac-address", "local-bd-address", "unique-chip-id"].contains(name), self.node(node)?[name]?.contains(where: { $0 != 0 }) == true {
            throw Failure(errorDescription: "The device tree has a number in “\(path)” that belongs to one board. It must be left empty.")
        }
        try change(node) { $0.set(name, value) }
    }
}

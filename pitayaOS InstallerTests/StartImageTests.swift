import Foundation
import Testing
import zlib
@testable import pitayaOS_Installer

// All of it is made up: a small tree with the nodes that the board's has, and a collection of a “kernel” and one kext

private func words(_ values: UInt32...) -> Data { values.withUnsafeBytes { Data($0) } }
private func longs(_ values: UInt64...) -> Data { values.withUnsafeBytes { Data($0) } }
/// One behind the other. Written with plus signs, so many are too much for the compiler.
private func joined(_ parts: Data...) -> Data { parts.reduce(Data(), +) }
private func text(_ value: String) -> Data { Data(value.utf8) + [0] }
private func node(_ name: String, _ properties: [(name: String, value: Data)] = [], _ children: [DeviceTree] = []) -> DeviceTree {
    var node = DeviceTree(name: name, properties)
    node.children = children
    return node
}

/// What isn't known yet, as the project DeviceTrees writes it.
private func open(_ name: String, _ size: Int) -> (name: String, value: Data) { (name, text("loader/\(name)/0x\(String(size, radix: 16))")) }
private func opened(_ tree: DeviceTree) -> DeviceTree {
    var tree = tree
    for index in tree.properties.indices where tree.properties[index].value.starts(with: Data("loader/".utf8)) { tree.properties[index].isPlaceholder = true }
    tree.children = tree.children.map(opened)
    return tree
}

/// The board's tree for one of the three starts.
private func board(_ stage: StartStage) -> DeviceTree {
    let isRecovery = stage == .recovery, isUpdate = stage == .update, isMacOS = stage == .macOS
    let policy = [("lp-nsih", 48), ("lp-lpnh", 48), ("lp-rpnh", 48), ("lp-spih", 48), ("lp-stng", 8), ("lp-smb0", 4), ("lp-smb1", 4), ("lp-smb2", 4), ("lp-hrlp", 1)].map { open($0.0, $0.1) }
    var chosen = [("dram-base", longs(0x80000)), open("dram-size", 8), open("unique-chip-id", 8), open("random-seed", 256), open("nvram-proxy-data", 0x10000), open("nvram-current-bank", 4), open("utc-time", 8),
                  isRecovery ? ("boot-nonce", words(1, 2)) : open("boot-nonce", 8), isRecovery ? ("boot-manifest-hash", Data(repeating: 1, count: 48)) : open("boot-manifest-hash", 48)]
    if !isUpdate { chosen.append(open("boot-uuid", 37)) }
    if isMacOS { chosen += [open("apfs-preboot-uuid", 37), open("boot-objects-path", 140), open("root-snapshot-name", 85)] }
    let hashes = [open("sfr-manifest-hash", 48)] + (isMacOS ? [open("system-volume-auth-blob", 208), open("base-system-volume-auth-blob", 208)] : [])
    let inside = (isRecovery ? [] : [node("secure-boot-hashes", hashes)]) + (isMacOS ? [node("boot-object-manifests", [open("lpol", 16)])] : [])
        + [node("asmb", isMacOS ? policy : []), node("memory-map", [open(isRecovery ? "PiDisk" : isUpdate ? "RAMDisk" : "TrustCache", 16)])]
    let processors = (0..<4).map { node("cpu\($0)", [("reg", words(UInt32($0) << 8)), ("timebase-frequency", words($0 == 0 ? 54_000_000 : 24_000_000)), ("fixed-frequency", words(24_000_000)), open("psci-entry-addr", 8)]) }
    let rp1 = node("rp1", [], [node("usb0"), node("usb1"), node("ethernet", [open("local-mac-address", 6)]), node("spi0", [], [node("spi-flash", [], [node("nvram", [("reg", words(0, 1))])])])])
    let radio = [node("cyw43455", [open("local-mac-address", 6), open("firmware", 48)]), node("bluetooth", [open("local-bd-address", 6), open("firmware", 16)])]
    return opened(node("device-tree", [("model", text(isMacOS ? "RaspberryPi5,1" : "VirtualMac2,1")), open("serial-number", 32)], [
        node("chosen", chosen, inside), node("cpus", [], processors), node("pram", [open("reg", 16)]),
        node("arm-io", [], [node("firmware", [open("supply-milliamps", 4)]), node("gpio", [open("pin-layout", 3)]), node("hevc"), node("iommu-codec")] + radio + [rp1]), node("sound"),
    ]))
}
private let boards = Dictionary(uniqueKeysWithValues: StageTrees.stages.map { ($0, board($0)) })
/// A finished one, without open places.
private let whole = try! StageTrees(trees: boards, rooms: .init(trustedPrograms: 0x4640_0000..<0x4650_0000, policy: 0x4650_0000..<0x4650_4000, nothing: 0x4650_4000), time: moment).tree(for: .macOS)

private let kernelStart: UInt64 = 0xFFFF_FE00_0700_4000
private let kernelUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, kextUUID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

/// Three segments: the headers, code that lies farther away in memory than in the file, and data that is larger in memory.
private func collection(start: UInt64 = kernelStart) -> Data {
    func header(_ type: UInt32, _ commands: [Data]) -> Data { words(0xFEED_FACF, 0x0100_000C, 0xC000_0002, type, UInt32(commands.count), UInt32(commands.reduce(0) { $0 + $1.count }), 0, 0) + commands.reduce(Data(), +) }
    func segment(_ place: UInt64, _ size: UInt64, _ offset: UInt64, _ length: UInt64) -> Data { joined(words(0x19, 72), Data(count: 16), longs(start + place, size, offset, length), Data(count: 16)) }
    func entry(_ name: String, _ place: UInt64, _ offset: UInt64) -> Data { joined(words(0x8000_0035, 72), longs(start + place, offset), words(32, 0), Data(name.utf8), Data(count: 40 - name.utf8.count)) }
    func own(_ uuid: UUID) -> Data { header(2, [words(0x1B, 24) + withUnsafeBytes(of: uuid.uuid) { Data($0) }]) }
    let thread = joined(words(5, 288), Data(count: 264), longs(start + 0x24000, 0))
    var file = header(12, [segment(0, 0x4000, 0, 0x4000), segment(0x24000, 0x4000, 0x4000, 0x4000), segment(0x28000, 0x13C000, 0x8000, 0x120000), segment(0x9_0000_0000, 0, 0, 0), thread, entry("com.apple.kernel", 0x1000, 0x1000), entry("io.xcr.MadeUp", 0x2000, 0x2000)])
    file += Data(count: 0x1000 - file.count) + own(kernelUUID)
    file += Data(count: 0x2000 - file.count) + own(kextUUID)
    file += Data(count: 0x4000 - file.count) + Data(repeating: 0xC0, count: 0x4000) + Data(repeating: 0xDA, count: 0x120000)
    return file
}

private let loader = Loader(binary: Data((0..<0x18).map { UInt8($0) }) + Data("planckB2".utf8) + Data((0x20..<1000).map { UInt8($0 % 251) }), head: Data(repeating: 0x1F, count: 128))
private let moment = Date(timeIntervalSince1970: 1_800_000_000)

private func image(collection file: Data = collection(), loader: Loader = loader, trees: [StartStage: DeviceTree] = boards, arguments: StageArguments = .standard(), build: String = "25G450", both: Bool = true) throws -> StartImage {
    StartImage(collection: file, loader: loader, trees: trees, arguments: arguments, build: build, time: moment, bothUSBControllers: both)
}

/// Changes a finished file at a place in memory, and makes the checksum right again: what is wrong then has to be seen by itself.
private func changed(_ file: Data, _ contents: StartImage.Contents, at place: Int, to bytes: Data) throws -> Data {
    let index = try #require(contents.pieces.firstIndex { $0.start <= place && place + bytes.count <= $0.end }), piece = contents.pieces[index]
    var file = file
    file.replaceSubrange(piece.offset + place - piece.start..<piece.offset + place - piece.start + bytes.count, with: bytes)
    let sum = file[piece.offset..<piece.offset + piece.size].withUnsafeBytes { crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    file.replaceSubrange(contents.loader.head.count + 32 + 32 * index + 24..<contents.loader.head.count + 32 + 32 * index + 32, with: longs(UInt64(sum)))
    return file
}

private func number(_ data: Data, _ offset: Int) -> UInt64 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) } }

private func message(_ work: () throws -> Any) -> String {
    do { _ = try work() } catch { return error.localizedDescription }
    return ""
}

struct DeviceTreeTests {
    @Test func isWrittenAsAppleDoes() throws {
        let tree = node("a", [("odd", Data([1, 2, 3, 4, 5]))], [node("b")])
        func field(_ name: String) -> Data { Data(name.utf8) + Data(count: 32 - name.utf8.count) }
        let bytes = joined(words(2, 1), field("name"), words(2), Data([0x61, 0, 0, 0]), field("odd"), words(5), Data([1, 2, 3, 4, 5, 0, 0, 0]), words(1, 0), field("name"), words(2), Data([0x62, 0, 0, 0]))
        #expect(try tree.contents() == bytes)
        #expect(try DeviceTree(bytes) == tree)
        // Also as a part of other data
        #expect(try DeviceTree((Data([9, 9, 9]) + bytes).dropFirst(3)) == tree)
        #expect(try DeviceTree(whole.contents()) == whole)
    }

    @Test func placeholdersHaveToBeReplaced() throws {
        var bytes = try node("a", [("size", text("loader/size/0x8"))]).contents()
        bytes[8 + 36 + 4 + 35] |= 0x80   // the top bit of its length
        var tree = try DeviceTree(bytes)
        #expect(tree.properties.last?.isPlaceholder == true)
        #expect(throws: DeviceTree.Failure.self) { try tree.contents() }
        tree.set("size", Data(count: 8))
        #expect(try DeviceTree(tree.contents())["size"] == Data(count: 8))
    }

    @Test func newPropertiesHaveTheirPlace() throws {
        var tree = node("a", [("x", Data()), ("y", Data())])
        tree.set("behind", Data(), after: "x")
        tree.set("in front", Data(), before: "x")
        tree.set("last", Data(), after: "nowhere")
        tree.set("y", Data([1]))
        #expect(tree.properties.map(\.name) == ["name", "in front", "x", "behind", "y", "last"])
        tree.set("a name that is longer than its 31 letters", Data())
        #expect(throws: DeviceTree.Failure.self) { try tree.contents() }
    }

    @Test func nodesAreFoundByPath() throws {
        var tree = whole
        #expect(tree.node("arm-io/rp1/spi0/spi-flash/nvram")?["reg"] == words(0, 1))
        #expect(tree.node("") == whole && tree.node("arm-io/nothing") == nil)
        tree.removeNode("arm-io/rp1/usb1")
        tree.removeNode("arm-io/nothing/at/all")
        #expect(tree.node("arm-io/rp1")?.children.map(\.name) == ["usb0", "ethernet", "spi0"])
        #expect(message { try tree.change("arm-io/nothing") { $0.remove("x") } }.contains("arm-io/nothing"))
    }

    @Test func damagedTreesAreRefused() throws {
        let bytes = try whole.contents()
        for count in 0..<bytes.count { #expect(throws: DeviceTree.Failure.self) { try DeviceTree(bytes.prefix(count)) } }
        #expect(throws: DeviceTree.Failure.self) { try DeviceTree(bytes + Data(count: 4)) }
        var deep = node("a")
        for _ in 0..<40 { deep = node("a", [], [deep]) }
        #expect(throws: DeviceTree.Failure.self) { try DeviceTree(deep.contents()) }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var bytes = bytes
            for _ in 0..<3 { bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: 0...255, using: &random) }
            _ = try? DeviceTree(bytes)   // must not crash
        }
    }

    private static let rooms = StageTrees.Rooms(trustedPrograms: 0x4640_0000..<0x4650_0000, policy: 0x4650_0000..<0x4650_4000, nothing: 0x4650_4000)
    private func trees(_ trees: [StartStage: DeviceTree] = boards, both: Bool = true) -> StageTrees { StageTrees(trees: trees, rooms: Self.rooms, time: moment, bothUSBControllers: both) }

    /// Last in its node and only once, in every start, and the node is made where it is missing.
    @Test func versionForTheStartPage() throws {
        var all = boards
        for stage in all.keys where stage != .recovery { try all[stage]?.change("chosen") { $0.children.append(node("manifest-properties", [("love", text("old")), ("iuos", words(1))])) } }
        var with = trees(all); with.macOSVersion = "25.7.450.0.0,0"
        for stage in StartStage.allCases {
            let found = try #require(try with.tree(for: stage).node("chosen/manifest-properties"))
            #expect(found.properties.map(\.name) == (stage == .recovery ? ["name", "love"] : ["name", "iuos", "love"]) && found["love"] == text("25.7.450.0.0,0") && found["love"]?.count == 15, "\(stage)")
            #expect(try trees(all).tree(for: stage).node("chosen/manifest-properties")?["love"] == (stage == .recovery ? nil : text("old")))
        }
    }

    /// The loader finds room for everything that it says about the partition, in every start.
    @Test func partitionForTheSettings() throws {
        let node = opened(DeviceTree(name: "pitaya-nor", [("compatible", text("xcr,pitaya-nor"))] + [("memory", 16), ("drive-serial", 40), ("disk-uuid", 16), ("partition-uuid", 16), ("partition-start", 8), ("partition-size", 8), ("store-id", 16), ("layout-version", 4), ("state", 4), ("reason", 128)].map { open($0.0, $0.1) }))
        var all = boards
        for stage in all.keys {
            all[stage]?.children.append(node)
            try all[stage]?.change("chosen") { $0.properties.append(.init(name: "pitaya-nor-owner", value: open("pitaya-nor-owner", 16).1, isPlaceholder: true)) }
        }
        for stage in StartStage.allCases {
            let tree = try trees(all).tree(for: stage)
            #expect(tree.node("pitaya-nor")?["memory"] == Data(count: 16) && tree.node("pitaya-nor")?["reason"] == Data(count: 128) && tree.node("pitaya-nor")?["drive-serial"] == Data(count: 40), "\(stage)")
            #expect(tree.node("chosen")?["pitaya-nor-owner"] == Data(count: 16) && tree.node("chosen")?["nor-choice"] == nil)
            #expect(try trees().tree(for: stage).node("chosen")?["pitaya-nor-owner"] == nil)
        }
        try StageTrees.checkStore(in: all, isNeeded: true); try StageTrees.checkStore(in: all, isNeeded: false); try StageTrees.checkStore(in: boards, isNeeded: false)
        #expect(throws: DeviceTree.Failure.self) { try StageTrees.checkStore(in: boards, isNeeded: true) }
        all[.recovery] = boards[.recovery]
        for isNeeded in [true, false] { #expect(throws: DeviceTree.Failure.self) { try StageTrees.checkStore(in: all, isNeeded: isNeeded) } }
    }

    /// Recovery and the installer never see a card, whatever the trees have.
    @Test func cardSlotIsForEveryDay() throws {
        func all(_ more: [(String, Data)] = []) throws -> [StartStage: DeviceTree] {
            var all = boards
            for stage in all.keys { try all[stage]?.change("arm-io") { $0.children.append(DeviceTree(name: "sdhci", [("compatible", text("brcm,bcm2712-sdhci"))] + more)) } }
            return all
        }
        var with = try trees(all()); with.hasCardSlot = true
        for stage in StartStage.allCases {
            let slot = try with.tree(for: stage).node("arm-io/sdhci")
            #expect([.recovery, .update].contains(stage) ? slot == nil : slot?["cards"] == text("all"), "\(stage)")
            #expect(try trees(all()).tree(for: stage).node("arm-io/sdhci") == nil, "without its driver: \(stage)")
        }
        with = trees(); with.hasCardSlot = true
        #expect(throws: DeviceTree.Failure.self) { try with.tree(for: .macOS) }
        for test in ["write-range", "only-card", "modes"] {
            with = try trees(all([(test, words(1))])); with.hasCardSlot = true
            #expect(message { _ = try with.tree(for: .macOS) }.contains(test))
        }
    }

    /// A loader that doesn't know the node would let macOS write over memory of others.
    @Test func memoryForPicturesNeedsItsLoader() throws {
        let knows = Data("x[board] vram at \0".utf8), old = Data("[board] sound".utf8)
        func with(_ stage: StartStage, _ place: Data?) -> [StartStage: DeviceTree] {
            var all = boards
            all[stage]?.children.append(DeviceTree(name: "vram", place.map { [("reg", $0)] } ?? []))
            return all
        }
        let right = with(.macOS, words(0, 0, 0x1000_0000))
        try StageTrees.checkPictureMemory(in: boards, loader: old)
        try StageTrees.checkPictureMemory(in: right, loader: knows)
        #expect(throws: DeviceTree.Failure.self) { try StageTrees.checkPictureMemory(in: right, loader: old) }
        for wrong in [with(.macOS, words(1, 0, 0x1000_0000)), with(.macOS, words(0, 0)), with(.macOS, nil), with(.recovery, words(0, 0, 0x1000_0000))] { #expect(throws: DeviceTree.Failure.self) { try StageTrees.checkPictureMemory(in: wrong, loader: knows) } }
        // It reaches the image as it is
        #expect(try trees(right).tree(for: .macOS).node("vram")?["reg"] == words(0, 0, 0x1000_0000))
    }

    /// Between the version for the start page and the word for a start without a desktop, in every start, and only for a kernel that knows it.
    @Test func oneProgressBar() throws {
        var old = boards
        for stage in old.keys { try old[stage]?.change("chosen") { $0.set("progress-meter-end", words(7)) } }
        for stage in StartStage.allCases {
            var with = trees(old); with.hasProgressMeter = true; with.setupNumber = 1; with.macOSVersion = "25.7.450.0.0,0"
            let chosen = try #require(try with.tree(for: stage).node("chosen"))
            #expect(chosen["progress-meter-start"] == words(.max) && chosen["progress-meter-end"] == words(0))
            #expect(chosen.properties.suffix([.recovery, .update].contains(stage) ? 2 : 4).map(\.name) == StageTrees.meterNames + ([.recovery, .update].contains(stage) ? [] : ["pitaya-text", "pitaya-setup"]), "\(stage)")
            #expect(try trees(old).tree(for: stage).node("chosen")?["progress-meter-end"] == nil)
        }
    }

    /// Only macOS's own start, and only with a display driver that knows it: else the loader must find no room for it.
    @Test func textStartNeedsItsLoader() throws {
        for stage in StartStage.allCases {
            let isMacOS = [.firstStart, .macOS].contains(stage)
            var with = try trees(boards); with.hasTextStart = true; with.setupNumber = 1
            let chosen = try #require(try with.tree(for: stage).node("chosen"))
            #expect(chosen["text-start"] == (isMacOS ? words(0) : nil))
            if isMacOS { #expect(chosen.properties.suffix(3).map(\.name) == ["pitaya-text", "text-start", "pitaya-setup"]) }
            #expect(try trees(boards).tree(for: stage).node("chosen")?["text-start"] == nil, "a loader that doesn't know it")
        }
    }

    @Test func earlyPictureNeedsItsDriver() throws {
        func all(_ value: Data?) throws -> [StartStage: DeviceTree] {
            var all = boards
            for stage in all.keys { try all[stage]?.change("arm-io") { $0.children.removeAll { $0.name == "screen" }; $0.children.append(node("screen", [("compatible", text("x"))] + (value.map { [("early-picture", $0)] } ?? []) + [("reg", words(1))])) } }
            return all
        }
        for stage in StartStage.allCases {
            let isMacOS = [.firstStart, .macOS].contains(stage)
            for value in [Data(count: 164), words(7)] {
                var with = try trees(all(value))
                #expect(try with.tree(for: stage).node("arm-io/screen")?.properties.map(\.name) == ["name", "compatible", "reg"], "without its driver: \(stage)")
                with.hasEarlyPicture = true
                let screen = try #require(try with.tree(for: stage).node("arm-io/screen"))
                #expect(screen["early-picture"] == (isMacOS ? Data(count: 164) : nil) && screen.properties.map(\.name) == (isMacOS ? ["name", "compatible", "early-picture", "reg"] : ["name", "compatible", "reg"]), "\(stage)")
            }
            // A tree that doesn't have it gets none, whatever the driver knows
            var with = try trees(all(nil)); with.hasEarlyPicture = true
            #expect(try with.tree(for: stage).node("arm-io/screen")?["early-picture"] == nil)
            with = trees(); with.hasEarlyPicture = true
            #expect(try with.tree(for: stage) == trees().tree(for: stage))
        }
    }

    /// The last in macOS's memory map, and in no other start: 16 zeros, until the loader knows the place.
    @Test func passwordPageHasItsPlace() throws {
        var old = boards
        for stage in old.keys { try old[stage]?.change("chosen/memory-map") { $0.set("PitayaPage", words(7)) } }
        for stage in StartStage.allCases {
            var with = trees(old); with.hasPasswordPage = true
            let map = try #require(try with.tree(for: stage).node("chosen/memory-map")), isMacOS = [.firstStart, .macOS].contains(stage)
            #expect(map["PitayaPage"] == (isMacOS ? Data(count: 16) : nil) && (map.properties.last?.name == "PitayaPage") == isMacOS, "\(stage)")
            #expect(try trees(old).tree(for: stage).node("chosen/memory-map")?["PitayaPage"] == nil)
        }
    }

    @Test func bothHalvesOfTheSetupsWord() {
        let old = Data("x\0pitaya-setup\0y".utf8), new = Data("x\0pitaya-setup\0pitaya-setup-\0".utf8)
        #expect(InstallerBuild.agree(loader: old, setup: old) && InstallerBuild.agree(loader: new, setup: new) && !InstallerBuild.agree(loader: new, setup: old) && !InstallerBuild.agree(loader: old, setup: new))
    }

    @Test func roomForAStartWithoutADesktop() throws {
        var old = boards
        for stage in old.keys { try old[stage]?.change("chosen") { $0.set("pitaya-text", words(1)) } }
        for stage in StartStage.allCases {
            var with = trees(old); with.setupNumber = 1
            let chosen = try #require(try with.tree(for: stage).node("chosen"))
            #expect(chosen["pitaya-text"] == ([.recovery, .update].contains(stage) ? nil : words(0)), "\(stage)")
            if chosen["pitaya-text"] != nil { #expect(chosen.properties.suffix(2).map(\.name) == ["pitaya-text", "pitaya-setup"]) }
        }
    }

    /// Only macOS's own start has it, and only once: the loader compares it with macOS's settings.
    @Test func numberOfTheSetup() throws {
        var numbered = trees(), old = boards
        try old[.recovery]?.change("chosen") { $0.set("pitaya-setup", words(7)) }
        try old[.macOS]?.change("chosen") { $0.set("pitaya-setup", words(7)) }
        for boards in [boards, old] {
            numbered = trees(boards); numbered.setupNumber = 1
            #expect(try numbered.tree(for: .macOS).node("chosen")?.properties.filter { $0.name == "pitaya-setup" }.map(\.value) == [words(1)])
            #expect(try numbered.tree(for: .recovery).node("chosen")?["pitaya-setup"] == nil && numbered.tree(for: .update).node("chosen")?["pitaya-setup"] == nil)
            #expect(try trees(boards).tree(for: .macOS).node("chosen")?["pitaya-setup"] == nil)
        }
    }

    @Test func eachStartHasItsTree() throws {
        let recovery = try trees().tree(for: .recovery), update = try trees().tree(for: .update), macOS = try trees().tree(for: .macOS)
        #expect(try trees().tree(for: .firstStart) == macOS)
        // An empty list for Recovery, but a place for it
        #expect(recovery.node("chosen/memory-map")?.properties.map(\.name) == ["name", "PiDisk", "TrustCache"] && recovery.node("chosen/memory-map")?["TrustCache"] == longs(0x4650_4000, 0))
        #expect(update.node("chosen/memory-map")?.properties.map(\.name) == ["name", "RAMDisk"])
        #expect(macOS.node("chosen/memory-map")?["TrustCache"] == longs(0x4640_0000, 0x100000))
        #expect(macOS.node("chosen/boot-object-manifests")?["lpol"] == longs(0x4650_0000, 0x4000) && update.node("chosen/boot-object-manifests") == nil)
        #expect(recovery.node("chosen")?["boot-uuid"]?.count == 37 && update.node("chosen")?["boot-uuid"] == nil)
        // What a tree has already stays
        #expect(recovery.node("chosen")?["boot-nonce"] == words(1, 2) && update.node("chosen")?["boot-nonce"] == Data(count: 8))
        for tree in [recovery, update] { #expect(tree.node("arm-io/hevc") == nil && tree.node("arm-io/iommu-codec") == nil) }
        #expect(macOS.node("arm-io/hevc") != nil && macOS.node("arm-io/iommu-codec") != nil)
        // Apple's installer only knows Apple's machines
        #expect(recovery.model == "VirtualMac2,1" && update.model == "VirtualMac2,1" && macOS.model == "RaspberryPi5,1")
        for tree in [recovery, update, macOS] {
            #expect(tree["serial-number"] == Data(count: 32) && !tree.everything.contains { $0.property.isPlaceholder })
            #expect(tree.node("chosen")?["utc-time"] == longs(1_800_000_000) && tree.node("chosen")?["dram-base"] == longs(0x80000) && tree.node("chosen")?.children.last?.name == "bootloader")
            #expect(tree.node("arm-io/gpio")?["pin-layout"] == text("?0") && tree.node("arm-io/firmware")?["supply-milliamps"] == nil)
            #expect(tree.node("arm-io/cyw43455")?["firmware"] == Data(count: 48) && tree.node("arm-io/bluetooth")?["local-bd-address"] == Data(count: 6))
            #expect(tree.node("cpus")?.children.allSatisfy { $0["timebase-frequency"] == words(24_000_000) && $0["psci-entry-addr"] == longs(0x4100_0030) } == true)
        }
    }

    @Test func secondUSBControllerCanBeLeftOut() throws {
        for stage in StartStage.allCases {
            let both = try trees().tree(for: stage), one = try trees(both: false).tree(for: stage)
            #expect(both.node("arm-io/rp1/usb0") != nil && both.node("arm-io/rp1/usb1") != nil)
            #expect(one.node("arm-io/rp1/usb0") != nil && one.node("arm-io/rp1/usb1") == nil)
        }
    }

    /// A tree that was made for one board must not get into an image for others.
    @Test func numbersOfOneBoardAreRefused() throws {
        func error(_ change: (inout DeviceTree) throws -> Void) throws -> String {
            var tree = board(.recovery)
            try change(&tree)
            return message { try trees([.recovery: tree]).tree(for: .recovery) }
        }
        for name in ["local-mac-address", "serial-number", "unique-chip-id"] {
            #expect(try error { try $0.change("arm-io/rp1/usb0") { $0.set(name, Data([0, 0, 0, 0, 0, 1])) } }.contains("arm-io/rp1/usb0/\(name)"))
        }
        #expect(try error { try $0.change("arm-io/rp1/ethernet") { $0.set("local-mac-address", Data([2, 0, 0, 0, 0, 1])) } }.contains("belongs to one board"))
        #expect(try error { $0.set("serial-number", Data(repeating: 0x31, count: 32)) }.contains("belongs to one board"))
        #expect(try error { $0.removeNode("arm-io/rp1/ethernet") }.contains("arm-io/rp1/ethernet"))
    }

    /// planckBoot would stop on the board over each of these, or the kernel would get a text in place of a number.
    @Test func treesThatDontFitAreRefused() throws {
        func error(_ stage: StartStage, _ change: (inout DeviceTree) throws -> Void) throws -> String {
            var tree = board(stage)
            try change(&tree)
            return message { try trees([stage: tree]).tree(for: stage) }
        }
        func setOpen(_ tree: inout DeviceTree, _ path: String, _ name: String, _ size: Int) throws { try tree.change(path) { $0.set(name, open(name, size).value); $0 = opened($0) } }
        #expect(try error(.macOS) { try setOpen(&$0, "chosen", "boot-objects-path", 100) }.contains("room for 100 bytes"))
        #expect(try error(.update) { try setOpen(&$0, "arm-io/rp1/usb0", "something-new", 8) }.contains("something-new"))
        #expect(try error(.update) { try $0.change("chosen/secure-boot-hashes") { $0.remove("sfr-manifest-hash") } }.contains("sfr-manifest-hash"))
        #expect(try error(.recovery) { $0.removeNode("cpus/cpu3") }.contains("four processors"))
        #expect(try error(.recovery) { try $0.change("cpus/cpu1") { $0.set("fixed-frequency", words(1)) } }.contains("another clock"))
        #expect(message { try trees([:]).tree(for: .macOS) }.contains("no device tree"))
    }
}

struct StartImageTests {
    @Test func argumentsOfAnInstallation() {
        let all = StageArguments.standard()
        #expect(all.common == "debug=0xa serial=3 -noprogress -v cpus=4 -no_sigsys fips_mode=0x40 amfi_get_out_of_my_way=1 amfi_allow_any_signature=1 -wdt-no-iokit dk=0 wdt=-1 vcmirror=0 bcm2712-full-clocks=1")
        #expect(all.more == [
            .recovery: "dyld_flags=0x9 bcm2712-display-dark=0 v3dmetal=2 v3dgl=1 serial_restart=1 -unsealed_root bcm2712-display-fill=1",
            .update: "dyld_flags=0x9 -restore rd=md0 bcm2712-display-fill=1",
            .firstStart: "bcm2712-display-fill=1",
            .macOS: "serial_restart=1 hevc=decoder iommu=decoder v3dmetal=2 v3dgl=1 bcm2712-display-fill=1 pi_setup=1",
        ])
        #expect(all.line(for: .firstStart) == all.common + " bcm2712-display-fill=1")
        let few = StageArguments.standard(filmDecoder: false, graphics: false, setup: nil)
        #expect(few.more[.macOS] == "serial_restart=1 bcm2712-display-fill=1")
        #expect(few.more[.recovery] == "dyld_flags=0x9 bcm2712-display-dark=0 serial_restart=1 -unsealed_root bcm2712-display-fill=1")
        #expect(StageArguments.standard(setup: 2).more[.macOS]?.hasSuffix(" pi_setup=2") == true)
    }

    /// Where planckBoot looks for it: in the last 4096 bytes of the room for Apple's lists.
    @Test func ownProgramsAreHandedOver() throws {
        func list(_ rows: [UInt8], version: UInt8 = 2, count: UInt8? = nil) -> Data { Data([version, 0, 0, 0]) + Data(repeating: 7, count: 16) + Data([count ?? UInt8(rows.count), 0, 0, 0]) + rows.flatMap { [$0] + Data(count: 19) + [2, 0, 0, 0] } }
        var with = try image(); with.ownPrograms = list([1, 5, 9])
        let file = try with.contents(), contents = try StartImage.check(file)
        #expect(try contents.ownPrograms == list([1, 5, 9]) && StartImage.check(image().contents()).ownPrograms == nil)
        let room = try #require(contents.trees[.macOS]?.node("chosen/memory-map")?["TrustCache"]), place = Int(room.read(UInt64.self, at: 0) + room.read(UInt64.self, at: 8)) - 4096
        let piece = try #require(contents.pieces.first { $0.start <= place && place < $0.end })
        #expect(file.subdata(in: piece.offset + place - piece.start..<piece.offset + place - piece.start + 96) == list([1, 5, 9]))
        // The kernel would stop the start over these
        for bad in [Data(), list([]), list([5, 1]), list([1, 1]), list([1], version: 1), list([1], count: 2), list([1]).dropLast()] {
            with.ownPrograms = bad
            #expect(message { try with.contents() }.contains("trusted programs"))
        }
    }

    @Test func saysWhatWasPutIn() throws {
        let file = try image().contents(), contents = try StartImage.check(file)
        #expect(contents.build == "25G450" && contents.arguments == .standard() && contents.time == moment)
        #expect(contents.kexts == ["com.apple.kernel": kernelUUID, "io.xcr.MadeUp": kextUUID])
        #expect(contents.loader.head == loader.head && contents.loader.binary == loader.binary + Data(count: 24))
        #expect(Set(contents.trees.keys) == [.recovery, .update, .macOS])
        #expect(contents.trees[.macOS]?.node("arm-io/rp1/usb1") != nil)
        // Also as a part of other data
        #expect(try StartImage.check((Data([1, 2, 3]) + file).dropFirst(3)).build == "25G450")
    }

    /// Recovery with drivers of its own: macos.img is for the installed macOS alone.
    private func pair() throws -> (macOS: Data, recovery: Data) {
        var two = try image()
        two.recoveryCollection = collection(start: kernelStart + 0x200_0000)
        return (try two.contents(), try #require(try two.recoveryContents()))
    }

    @Test func recoveryCanHaveItsOwnDrivers() throws {
        #expect(try image().recoveryContents() == nil)
        let files = try pair(), macOS = try StartImage.check(files.macOS), recovery = try StartImage.checkRecovery(files.recovery), standard = StageArguments.standard()
        #expect(macOS.part == .macOS && recovery.part == .recovery && Set(macOS.trees.keys) == [.macOS] && Set(recovery.trees.keys) == [.recovery, .update])
        #expect(try StartImage.check(image().contents()).part == .whole)
        for contents in [macOS, recovery] {
            for stage in contents.part.stages { #expect(contents.arguments.line(for: stage) == standard.line(for: stage)) }
            #expect(contents.build == "25G450" && contents.time == moment && contents.kexts.count == 2)
        }
        #expect(recovery.trees[.recovery]?.node("sound") == nil && recovery.trees[.update]?.node("sound") == nil && macOS.trees[.macOS]?.node("sound") != nil)
        // As the loader reads it: the head, and that nothing lies outside of what it gives up for it
        #expect(files.recovery.starts(with: Data("PLANCKRC".utf8) + words(2, UInt32(recovery.pieces.count))) && number(files.recovery, 48) == UInt64(files.recovery.count) && number(files.recovery, 40) == 0x4700_4000)
        #expect(recovery.pieces.first.map { $0.start >= 0x4300_0000 } == true && recovery.pieces.last?.end == 0x4700_4000)
        // Neither is taken for the other
        #expect(throws: StartImage.Failure.self) { try StartImage.check(files.recovery) }
        #expect(throws: StartImage.Failure.self) { try StartImage.checkRecovery(files.macOS) }
        // An older loader would start Recovery with the everyday drivers, or not at all
        var old = try image(loader: Loader(binary: Data(count: 1000), head: loader.head))
        #expect(try old.contents().count > 0)
        old.recoveryCollection = collection()
        #expect(message { try old.recoveryContents() ?? Data() }.contains("second file"))
    }

    @Test func damageOfTheSecondFileIsSeen() throws {
        let file = try pair().recovery, contents = try StartImage.checkRecovery(file), table = 64 + 32 * contents.pieces.count
        for place in Array(0..<table) + contents.pieces.map({ $0.offset + $0.size / 2 }) + Array(stride(from: table, to: file.count, by: 9973)) {
            var bad = file
            bad[place] ^= 0x10
            #expect(throws: (any Error).self, "byte \(place)") { try StartImage.checkRecovery(bad) }
        }
        for count in [0, 7, 63, 64, 4096, file.count - 4096, file.count - 1] { #expect(throws: StartImage.Failure.self) { try StartImage.checkRecovery(file.prefix(count)) } }
        #expect(throws: StartImage.Failure.self) { try StartImage.checkRecovery(file + Data(count: 4096)) }
    }

    /// The loader counts failed starts by it: a file that was mended must not begin with those of the one before.
    @Test func eachFileHasItsNumber() throws {
        func number(_ image: StartImage) throws -> UInt32 { try image.contents().suffix(0x4000).withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0xC48, as: UInt32.self) } }
        var other = StageArguments.standard()
        other.more[.macOS] = "dyld_flags=0"
        let first = try number(image())
        #expect(try first != 0 && first == number(image()) && first != number(image(arguments: other)))
        #expect(try first != number(image(loader: Loader(binary: loader.binary + [1], head: loader.head))))
    }

    @Test func sameInputMakesTheSameFile() throws {
        #expect(try image().contents() == image().contents())
        #expect(try StartImage.check(image(both: false).contents()).trees[.recovery]?.node("arm-io/rp1/usb1") == nil)
    }

    /// Followed as the program in front does it: from the table to the places in memory.
    @Test func everythingLiesInItsPlace() throws {
        let file = try image().contents(), contents = try StartImage.check(file)
        #expect(file[128..<136] == Data("MACOSIMG".utf8) && number(file, 144) == 0x4300_4000 + 0x24000)
        #expect(contents.pieces.allSatisfy { $0.offset % 4096 == 0 && $0.size % 32 == 0 && $0.size <= 0x100000 })
        #expect(contents.pieces.first?.start == 0x4100_0000 && contents.pieces.last?.end == 0x4700_4000)
        func memory(_ place: Int, _ size: Int) -> Data? {
            contents.pieces.first { $0.start <= place && place + size <= $0.end }.map { file.subdata(in: $0.offset + place - $0.start..<$0.offset + place - $0.start + size) }
        }
        #expect(memory(0x4300_4000 + 0x24000, 0x4000) == Data(repeating: 0xC0, count: 0x4000))
        #expect(memory(0x4300_4000 + 0x28000 + 0x11FFFE, 4) == Data([0xDA, 0xDA, 0, 0]))
        let arguments = try #require(memory(0x4700_0000, 0x4000))
        #expect(number(arguments, 0) == 0x0002_0002 && number(arguments, 8) == 0xFFFF_FE00_0700_0000 && number(arguments, 16) == 0x4300_0000 && number(arguments, 24) == 0 && number(arguments, 32) == 0x4700_4000)
        // The collection ends at 0x43168000; behind it are the rooms for the lists and the policy, and a page of zeros
        #expect(number(arguments, 0x808) == 0x4316_8000 + 0x108000 && number(arguments, 96) == 0xFFFF_FE00_0700_0000 + number(arguments, 0x828) - 0x4300_0000)
        #expect(arguments.dropFirst(0x838).starts(with: Data("dyld_flags=0x9 bcm2712-display-dark=0".utf8)) && arguments.dropFirst(0xC38).starts(with: Data("25G450\0".utf8)))
    }

    @Test func everyDamageIsSeen() throws {
        let file = try image().contents(), pieces = try StartImage.check(file).pieces
        for (number, piece) in pieces.enumerated() {
            var bad = file
            bad[piece.offset + piece.size / 2] ^= 1
            #expect(message { try StartImage.check(bad) }.contains("piece \(number) "))
        }
        // The table, and then places all over the file. Only the program in front has no checksum
        let table = 128 + 32 + 32 * pieces.count + 16
        for place in Array(128..<table) + Array(stride(from: table, to: file.count, by: 9973)) {
            var bad = file
            bad[place] ^= 0x10
            #expect(throws: (any Error).self, "byte \(place)") { try StartImage.check(bad) }
        }
        for count in [0, 7, 128, 160, 4096, file.count - 4096, file.count - 1] { #expect(throws: StartImage.Failure.self) { try StartImage.check(file.prefix(count)) } }
        #expect(throws: StartImage.Failure.self) { try StartImage.check(file + Data(count: 4096)) }
    }

    /// Wrong contents whose checksums are right.
    @Test func wrongContentsAreSeen() throws {
        let file = try image().contents(), contents = try StartImage.check(file), arguments = 0x4700_0000
        for (place, value) in [(8, 0), (16, 0x4000_0000), (24, 1), (32, 0x4700_8000), (96, 0), (0x800, 0), (0x808, 0x4300_0000), (0x810, 16), (0x818, .max), (0x828, 0x4700_0000), (0x830, 0xFFFF_FFFF)] as [(Int, UInt64)] {
            #expect(throws: (any Error).self, "place \(place)") { try StartImage.check(changed(file, contents, at: arguments + place, to: longs(value))) }
        }
        // Between our own list and the trees. Without the list there would be only zeros around, which the file leaves out
        var with = try image(); with.ownPrograms = Data([2, 0, 0, 0]) + Data(count: 16) + Data([1, 0, 0, 0]) + Data(count: 20) + Data([2, 0, 0, 0])
        let listed = try with.contents(), listedContents = try StartImage.check(listed)
        for (place, what) in [(0x4326_6000, "TrustCache"), (0x4326_7100, "trusted programs"), (0x4326_9000, "“lpol” isn’t empty"), (0x4326_D000, "place for lists")] {
            #expect(message { try StartImage.check(changed(listed, listedContents, at: place, to: Data([1]))) }.contains(what), "\(what)")
        }

        // The serial number of a board in Recovery's tree
        let page = try #require(contents.pieces.last), tree = Int(number(file, page.offset + arguments - page.start + 0x808)), recovery = try #require(contents.trees[.recovery]).contents()
        let serial = try #require(recovery.range(of: Data("serial-number".utf8))).lowerBound + 36
        #expect(message { try StartImage.check(changed(file, contents, at: tree + serial, to: Data("X".utf8))) }.contains("serial-number"))

        var random = SystemRandomNumberGenerator()
        for start in [arguments..<arguments + 0x900, tree..<tree + 2000, 0x4300_4000..<0x4300_4400, 0x4300_5000..<0x4300_5040] {
            for _ in 0..<40 { _ = try? StartImage.check(changed(file, contents, at: .random(in: start, using: &random), to: Data([.random(in: 0...255, using: &random)]))) }   // must not crash
        }
    }

    @Test func badCollectionsAreRefused() throws {
        let good = collection()
        #expect(message { try image(collection: collection(start: kernelStart + 0x4000)).contents() }.contains("another place in memory"))
        // 32 MB farther fits, as the kernel's own steps are that large
        let far = try image(collection: collection(start: kernelStart + 0x200_0000)).contents(), page = Data(far.suffix(0x4000))
        #expect(try StartImage.check(far).kexts.count == 2)
        // The kernel has to be told its own addresses then, not the usual ones
        #expect(number(page, 8) == 0xFFFF_FE00_0900_0000 && number(page, 96) == 0xFFFF_FE00_0900_0000 + number(page, 0x828) - 0x4300_0000)
        #expect(message { try StartImage.check(changed(far, StartImage.check(far), at: 0x4700_0008, to: longs(0xFFFF_FE00_0700_0000))) }.contains("arguments"))
        for count in [0, 31, 32, 200, 0x4000, good.count - 1] { #expect(throws: StartImage.Failure.self) { try image(collection: good.prefix(count)).contents() } }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<150 {
            var bad = good
            for _ in 0..<2 { bad[Int.random(in: 0..<800, using: &random)] = .random(in: 0...255, using: &random) }
            _ = try? image(collection: bad).contents()   // must not crash
        }
    }

    @Test func limitsOfTheLoaderAreKept() throws {
        func refuses(_ image: StartImage) -> Bool { (try? image.contents()) == nil }
        var long = StageArguments.standard()
        long.more[.update] = String(repeating: "x", count: 256)
        #expect(try refuses(image(arguments: long)))
        long.more[.update] = String(repeating: "x", count: 255)
        #expect(try !refuses(image(arguments: long)))
        long.common = String(repeating: "x", count: 644)
        #expect(try refuses(image(arguments: long)))
        #expect(try refuses(image(arguments: StageArguments(common: "a\nb", more: [:]))))
        #expect(try refuses(image(build: "")) && refuses(image(build: "a build that is too long")))
        #expect(try refuses(image(loader: Loader(binary: Data(count: 0x70000), head: loader.head))) && refuses(image(loader: Loader(binary: loader.binary, head: Data(count: 100)))))
    }
}

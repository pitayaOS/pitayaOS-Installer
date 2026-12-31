import CryptoKit
import Foundation
import Testing
@testable import pitayaOS_Installer

/// What is written to a drive, on image files only and with made-up contents. Apple's own programs judge it.
struct DriveImageTests {
    private static let mebibyte: Int64 = 1 << 20

    private func folder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func noise(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { if let start = $0.baseAddress { arc4random_buf(start, count) } }
        return data
    }

    // MARK: Sizes and places

    /// Sizes of drives on sale.
    @Test(arguments: [(128, 128_035_676_160), (256, 256_060_514_304), (512, 512_110_190_592), (1000, 1_000_204_886_016), (2000, 2_000_398_934_016)] as [(Int, Int64)])
    func standardSizes(gigabytes: Int, bytes: Int64) {
        #expect(ImageSettings.bytes(ofStandard: gigabytes) == bytes)
    }

    @Test func everyOfferedSizeWorks() throws {
        for size in ImageSettings.standardSizes {
            for sector in ImageSettings.sectorSizes { #expect(ImageSettings(size: .standard(size), sectorSize: sector).problem(minimum: 64 << 30) == nil) }
            _ = try DriveLayout(size: ImageSettings.bytes(ofStandard: size))
        }
    }

    @Test func customSizes() {
        func problem(_ text: String, _ sector: Int = 512) -> String? { ImageSettings(size: .custom, customBytes: text, sectorSize: sector).problem(minimum: 64 << 30) }
        #expect(problem("1,000,204,886,016") == nil)
        #expect(problem("1000204886528") == nil)
        #expect(problem("1000204886016", 4096) != nil, "our loader can’t read such a drive")
        #expect(problem("1000204886017") != nil)
        #expect(problem("64023257088") != nil, "Apple’s package and macOS don’t fit on it")
        #expect(problem("1000") != nil)
        #expect(problem("-1000204886016") != nil)
        #expect(problem("") != nil)
        #expect(problem("1 TB") != nil)
    }

    /// The first is a drive on which macOS was installed. The places of its partitions were read from it.
    @Test(arguments: [(2_000_398_934_016, 1_991_598_145_536, 1_995_030_134_784), (128_035_676_160, 119_234_625_536, 122_666_614_784), (256_060_514_304, 247_259_463_680, 250_691_452_928)] as [(Int64, Int64, Int64)])
    func layoutOfADrive(size: Int64, macOS: Int64, recovery: Int64) throws {
        let layout = try DriveLayout(size: size)
        #expect(layout.table.partitions.map(\.name) == ["iBootSystemContainer", "FIRMWARE", "RecoveryImage", "Macintosh HD", "Recovery"])
        #expect(layout.table.partitions.map(\.start) == [1_048_576, 210_763_776, 1_284_505_600, 3_431_989_248, recovery])
        #expect(layout.table.partitions.map(\.size) == [209_715_200, 1_073_741_824, 2_147_483_648, macOS, 5_368_709_120])
        #expect(layout.recoveryImage.type.littleEndianBytes == Data([0x45, 0x52, 0x49, 0x50, 0x4F, 0x43, 0x45, 0x56, 0x52, 0x59, 0x49, 0x4D, 0x41, 0x47, 0x45, 0x31]))
        #expect(layout.recovery.end <= layout.table.endingStart)
    }

    /// The partition for the settings lies behind FIRMWARE. All else keeps its order, and only macOS gets smaller.
    @Test func layoutWithSettingsOnTheDrive() throws {
        let with = try DriveLayout(size: 2_000_398_934_016, settings: .partition), without = try DriveLayout(size: 2_000_398_934_016), settings = try #require(with.settings)
        #expect(with.table.partitions.map(\.name) == ["iBootSystemContainer", "FIRMWARE", "PitayaNOR", "RecoveryImage", "Macintosh HD", "Recovery"] && without.settings == nil)
        #expect(settings.start == with.firmware.end && settings.start % 1_048_576 == 0 && settings.size == 16_777_216 && settings.end == with.recoveryImage.start)
        // As its page has the type on the drive
        #expect(settings.type.littleEndianBytes == Data([0xC9, 0x7A, 0xD4, 0xDD, 0x5D, 0xC7, 0xFE, 0x45, 0xA2, 0xA2, 0xD4, 0x78, 0x3A, 0x98, 0x5C, 0xAE]))
        #expect(with.recovery.start == without.recovery.start && with.macOS.size == without.macOS.size - 16_777_216 && with.recoveryImage.size == without.recoveryImage.size)
        #expect(with.complete.contains(settings.start..<settings.end), "an old store must not shine through")
    }

    /// Whoever writes over a drive in use has to know that a board's settings go with it.
    @Test(arguments: [SettingsPlace.chip, .partition]) func erasedSettingsAreSaid(place: SettingsPlace) throws {
        // No list offers the partition yet, so the board is made here
        let entry = try JSONDecoder().decode(ReleaseFile.Board.self, from: Data(#"{"id": "x", "name": "X", "manufacturer": "m", "identifier": "X1,1", "macOS": {"x": "tested"}}"#.utf8))
        let file = try JSONDecoder().decode(BoardFile.self, from: Data(#"{"chip": "s", "components": [], "missing": [], "options": [{"id": "nvram", "title": "NVRAM", "type": "choice", "default": "\#(place.rawValue)", "values": [{"value": "\#(place.rawValue)", "title": "T"}]}]}"#.utf8))
        let drive = Drive(id: 1, bsdName: "disk999", name: "Stick", size: 256 << 30, blockSize: 512, problem: nil, icon: nil)
        for destination in [BuildPlan.Destination.drive(drive), .images(ImageSettings())] {
            let plan = BuildPlan(board: Board(entry: entry, file: file), values: [:], components: [:], needs: BuildNeeds(), sources: { _ in .release }, release: "0", isListedMacOS: true, runsAnyProgram: true, destination: destination)
            #expect(plan.settingsPlace == place && plan.warning.contains("You can’t undo this") == plan.erasesDrive)
            #expect(plan.warning.contains("later erases everything on that drive") == (place == .partition && !plan.erasesDrive))
        }
    }

    @Test(arguments: [64_023_257_088, 119_999_999_488, 128_035_676_161, 0, -512] as [Int64]) func drivesThatDontWork(size: Int64) {
        #expect(throws: (any Error).self) { _ = try DriveLayout(size: size) }
    }

    // MARK: Partition table

    @Test func checksum() { #expect(CRC32.of(Data("123456789".utf8)) == 0xCBF4_3926) }

    @Test func partitionsMustNotOverlap() {
        func part(_ start: Int64, _ size: Int64) -> PartitionTable.Partition { .init(name: "x", type: DriveLayout.Kind.apfs, start: start << 20, size: size << 20) }
        #expect(throws: (any Error).self) { _ = try PartitionTable(size: 64 << 20, sector: 512, partitions: [part(1, 10), part(10, 5)]) }
        #expect(throws: (any Error).self) { _ = try PartitionTable(size: 64 << 20, sector: 512, partitions: [part(60, 4)]) }
        #expect(throws: (any Error).self) { _ = try PartitionTable(size: 64 << 20, sector: 512, partitions: [part(0, 4)]) }
    }

    /// While the image is made, the types change three times. The drive has to stay the same one.
    @Test func otherTypesKeepTheIdentifiers() throws {
        let table = try DriveLayout(size: 2_000_398_934_016).table, plain = table.changingTypes { _ in DriveLayout.Kind.plain }
        #expect(plain.id == table.id && plain.partitions.map(\.id) == table.partitions.map(\.id) && plain.partitions.map(\.start) == table.partitions.map(\.start))
        #expect(plain.partitions.allSatisfy { $0.type == DriveLayout.Kind.plain })
        #expect(plain.beginning != table.beginning && plain.changingTypes { old in table.partitions.first { $0.id == old.id }?.type ?? old.type }.beginning == table.beginning)
        let beginning = table.beginning
        #expect(beginning.read(UInt32.self, at: 458).littleEndian == 0xE8E0_88AF)
        #expect(beginning.read(Int64.self, at: 552).littleEndian == 2048 && beginning.read(Int64.self, at: 560).littleEndian == 3_907_028_991)
        #expect(table.endingStart + Int64(table.ending.count) == 2_000_398_934_016 && table.ending.dropFirst(16384).prefix(8) == Data("EFI PART".utf8))
    }

    // MARK: Settings

    /// The values that its page gives to check a program with.
    @Test func markOfTheSettingsStore() {
        let id = UUID(uuid: (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15))
        #expect(SettingsStore.mark(id: id, serial: 1).suffix(4) == Data([0xCA, 0x7B, 0x72, 0x48]))
        #expect(SettingsStore.mark(id: id, serial: 2).suffix(4) == Data([0xDA, 0x5E, 0xDB, 0x62]))
    }

    /// The power goes at any write, before, in the middle of or after it. Then there is no mark, or it belongs to what lies below it.
    @Test func noMarkStandsOverOtherContents() throws {
        struct PowerCut: Error {}
        let place = SettingsStore.marks, oldID = UUID(), newID = UUID()
        var old = Data(repeating: 0x55, count: SettingsStore.size)
        for (index, at) in place.enumerated() { old.replaceSubrange(at..<at + 4096, with: SettingsStore.mark(id: oldID, serial: UInt64(8 + index))) }
        var finished = 0
        for cut in 0..<10 {
            for share in [0, 2] {   // nothing of that write, or half of it
                var partition = old, writes = 0
                let isWhole = (try? SettingsStore.layOut(id: newID, write: { data, at in
                    defer { writes += 1 }
                    guard writes == cut else { partition.replaceSubrange(at..<at + data.count, with: data); return }
                    if share > 0 { partition.replaceSubrange(at..<at + data.count / share, with: data.prefix(data.count / share)) }
                    throw PowerCut()
                }, finish: {}, read: { partition.subdata(in: $0) })) != nil
                let contents = partition.prefix(place[0])
                let marks = place.enumerated().map { index, at in partition.subdata(in: at..<at + 4096) }
                if marks.contains(SettingsStore.mark(id: oldID, serial: 8)) || marks.contains(SettingsStore.mark(id: oldID, serial: 9)) { #expect(contents == old.prefix(place[0]), "cut at \(cut)") }
                let isNew = marks.contains(SettingsStore.mark(id: newID, serial: 1)) || marks.contains(SettingsStore.mark(id: newID, serial: 2))
                if isNew || isWhole { #expect(contents.allSatisfy { $0 == 0xFF }, "cut at \(cut)") }
                if isWhole { finished += 1; #expect(marks == [SettingsStore.mark(id: newID, serial: 1), SettingsStore.mark(id: newID, serial: 2)]) }
            }
        }
        // Four writes: each cut in both ways, and the other six runs to the end
        #expect(finished == 12)
        // What the drive gives back is something else
        #expect(throws: (any Error).self) { try SettingsStore.layOut(write: { _, _ in }, finish: {}, read: { Data(count: $0.count) }) }
    }

    // MARK: FIRMWARE

    /// The rules of the board's firmware: long lines are cut, and of two settings one is lost.
    @Test func boardConfiguration() {
        // An update changes the name in the first line and takes what a longer one needs from the second: one sector, and the file keeps its length
        #expect(DriveImage.boardConfiguration.hasPrefix("kernel=macos.img\n" + String(repeating: "#", count: 40) + "\n"))
        let text = DriveImage.boardConfiguration, lines = text.split(separator: "\n").filter { !$0.hasPrefix("#") }
        #expect(text.hasSuffix("\n") && !text.hasSuffix("\n\n") && text.split(separator: "\n").allSatisfy { $0.utf8.count <= 98 && !$0.hasPrefix(" ") })
        #expect(lines == ["kernel=macos.img", "arm_64bit=1", "os_check=0", "auto_initramfs=0", "max_framebuffers=2", "framebuffer_depth=32", "framebuffer_ignore_alpha=1", "disable_overscan=1", "dtoverlay=vc4-kms-v3d",
                          "pciex4_reset=0", "dtoverlay=nospi10", "enable_rp1_uart=1", "dtparam=uart0_console"])
    }

    /// The board's firmware and our loader look for the short name only.
    @Test func shortNames() {
        func short(_ names: String...) -> [String] { FATVolume.names(names).map { String(decoding: $0.short, as: UTF8.self) + " \($0.lowercase)" + ($0.isWhole ? "" : " long") } }
        #expect(short("config.txt", "planck.txt", "macos.img", "overlays", "SHA256", "package.tgz", "READ.me") == ["CONFIG  TXT 24", "PLANCK  TXT 24", "MACOS   IMG 24", "OVERLAYS    8", "SHA256      0", "PACKAGE TGZ 24", "READ    ME  16"])
        #expect(short("Config.txt") == ["CONFIG  TXT 0 long"])
        #expect(short("bcm2712-rpi-5-b.dtb", "bcm2712d0.dtbo", "BCM271~1.DTB", "ä.b.c", "nospi10.dtbo") == ["BCM271~2DTB 0 long", "BCM271~3DTB 0 long", "BCM271~1DTB 0", "B~1     C   0 long", "NOSPI1~1DTB 0 long"])
    }

    /// Our loader's way: only the root folder, only the short name.
    @Test func loaderFindsItsFile() throws {
        let contents = try FATVolume(label: "FIRMWARE", size: 512 << 20, sector: 512, files: [.init(path: "overlays/a.dtbo", contents: noise(5000)), .init(path: Loader.settingsFile, contents: Loader.settingsFileContents(.chip))]).contents()
        func number(_ at: Int) -> Int { Int(contents.read(UInt16.self, at: at).littleEndian) }
        let root = (number(14) + 2 * Int(contents.read(UInt32.self, at: 36).littleEndian)) * 512, name = Loader.settingsFile.uppercased().split(separator: ".")
        let entry = try #require(stride(from: root, to: root + 4096, by: 32).first { contents[$0..<$0 + 11] == Data((name[0].padding(toLength: 8, withPad: " ", startingAt: 0) + name[1]).utf8) })
        #expect(contents[entry + 11] & 0x18 == 0 && contents[13] == 8)
        let data = root + (number(entry + 26) - 2) * 4096
        #expect(contents[data..<data + number(entry + 28)] == Data("settings=chip\n".utf8))
    }

    @Test(arguments: [["a", "A"], ["a", "a/b"], ["a/b", "a"], ["a/b", "A/B"], [""], ["/a"], ["a//b"], ["a/"], ["../a"], ["a:b"], ["a."], ["a\n"]]) func namesThatDontWork(paths: [String]) {
        #expect(throws: (any Error).self) { _ = try FATVolume(label: "FIRMWARE", size: 512 << 20, sector: 512, files: paths.map { .init(path: $0, contents: Data([1])) }).contents() }
    }

    @Test func tooMuchForTheVolume() {
        #expect(throws: (any Error).self) { _ = try FATVolume(label: "FIRMWARE", size: 64 << 20, sector: 512, files: [.init(path: "a", contents: Data(count: 64 << 20))]).contents() }
    }

    // MARK: The file

    @Test func nothingGoesBehindAPartition() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let layout = try DriveLayout(size: 128_035_676_160), file = try DriveFile(creating: folder.appending(path: "drive.img"), size: layout.table.size), last = layout.recovery
        #expect(throws: (any Error).self) { try file.write(Data(count: 2), at: last.size - 1, in: last) }
        #expect(throws: (any Error).self) { try file.write(Data(count: 1), at: -1, in: last) }
        #expect(throws: (any Error).self) { try file.writeSkippingZeros(Data(count: Int(layout.bootContainer.size) + 1), in: layout.bootContainer) }
        #expect(throws: (any Error).self) { _ = try file.read(2, at: file.size - 1) }
        #expect(throws: (any Error).self) { _ = try file.read(1, at: -1) }
        #expect(throws: (any Error).self) { _ = try DriveFile(creating: file.url, size: 1 << 20) }
        #expect(throws: (any Error).self) { _ = try APFSContainer(file, at: layout.bootContainer) }
        try file.write(Data([1, 2]), at: last.size - 2, in: last)
        #expect(try file.read(3, at: last.end - 2) == Data([1, 2, 0]))
    }

    @Test func fullVersionOfMacOS() throws {
        func file(_ version: Any?) throws -> Data { try PropertyListSerialization.data(fromPropertyList: version.map { ["RestoreLongVersion": $0] } ?? [:] as [String: Any], format: .xml, options: 0) }
        #expect(try InstallerPackage.longVersion(file("25.7.450.0.0,0")) == "25.7.450.0.0,0")
        for wrong in [nil, "", "25", "25.7.450.0.0", "25.7.450.0,0", "25.7.450.0.0,0 ", 25] as [Any?] { #expect(try InstallerPackage.longVersion(file(wrong)) == nil) }
        #expect(InstallerPackage.longVersion(Data()) == nil)
    }

    @Test func manifestNamesAllThatMatters() throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let mebibyte = Self.mebibyte, size = 900 * mebibyte + 512, file = try DriveFile(creating: folder.appending(path: "drive.img"), size: size)
        let whole = PartitionTable.Partition(name: "x", type: DriveLayout.Kind.plain, start: 0, size: size), large = noise(Int(300 * mebibyte))
        try file.write(Data([1]), in: whole)
        try file.write(Data([1]), at: mebibyte, in: whole)
        try file.write(large, at: 500 * mebibyte, in: whole)
        try file.write(Data([1]), at: size - 1, in: whole)
        let manifest = try DriveManifest(file, sector: 512, complete: [0..<mebibyte, 10 * mebibyte..<20 * mebibyte, 900 * mebibyte..<size])
        func expect(_ isZero: Bool, _ offset: Int64, _ count: Int64) throws -> DriveManifest.Stretch {
            try .init(isZero: isZero, offset: offset * mebibyte, count: count, checksum: Data(SHA256.hash(data: file.read(Int(count), at: offset * mebibyte))))
        }
        #expect(try manifest.stretches == [expect(false, 0, mebibyte), expect(false, 1, mebibyte), expect(true, 10, 10 * mebibyte), expect(false, 500, 256 * mebibyte), expect(false, 756, 44 * mebibyte), expect(false, 900, 512)])
        #expect(try DriveManifest(text: manifest.text) == manifest)
        #expect(manifest.text.hasPrefix("size \(size)\nsector 512\ndata 0 1048576 "))
    }

    @Test func damagedManifests() {
        let sum = String(repeating: "0", count: 64), good = "size 2097152\nsector 512\ndata 0 1048576 \(sum)\nzero 1048576 1048576 \(sum)\n"
        #expect((try? DriveManifest(text: good)) != nil)
        for (old, new) in [("size 2097152", "size -1"), ("sector 512", "sector 0"), ("data", "date"), ("zero 1048576", "zero 0"), ("zero 1048576 1048576", "zero 1048576 1048577"), ("zero 1048576 1048576", "zero 1048576 \(Int64.max)"), (sum + "\nzero", "0\nzero"),
                           (sum + "\nzero", String(repeating: "x", count: 64) + "\nzero"), ("data 0", "data 512")] {
            #expect(throws: (any Error).self, "\(new)") { _ = try DriveManifest(text: good.replacingOccurrences(of: old, with: new)) }
        }
        #expect(throws: (any Error).self) { _ = try DriveManifest(text: "") }
    }

    @Test func checksumOfAPFS() {
        #expect(APFSContainer.checksum(Data(count: 4096)) == 0xFFFF_FFFF_FFFF_FFFF)
        var block = Data(count: 4096)
        block.write(UInt32(1).littleEndian, at: 4092)
        // One number, 1, at the end: both sums are 1
        #expect(APFSContainer.checksum(block) == 1 << 32 | 0xFFFF_FFFD)
    }

    /// A wrong byte in the finished image: in either table, in FIRMWARE, or in Recovery.
    @Test func damageInTheImageIsSeen() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let layout = try DriveLayout(size: 128_035_676_160), recovery = folder.appending(path: "recovery.img"), firmware = noise(3_000_000), file = try DriveFile(creating: folder.appending(path: "drive.img"), size: layout.table.size)
        try noise(3 << 20 | 512).write(to: recovery)
        try file.write(layout.table)
        try file.writeSkippingZeros(firmware, in: layout.firmware)
        try await RecoveryPartition.write(disk: recovery, to: FileHandle(forUpdating: file.url), at: layout.recoveryImage.start, size: layout.recoveryImage.size)
        func check() async throws { try await DriveImage.check(file.url, layout: layout, firmware: firmware, recoveryDisk: recovery) }
        try await check()
        let whole = PartitionTable.Partition(name: "x", type: DriveLayout.Kind.plain, start: 0, size: file.size)
        for place in [510, 1024, layout.table.endingStart, file.size - 512, layout.firmware.start + 2_999_999, layout.recoveryImage.start + 30, layout.recoveryImage.start + 2 * Self.mebibyte] {
            let old = try file.read(1, at: place)
            try file.write(Data([old[0] ^ 1]), at: place, in: whole)
            await #expect(throws: (any Error).self, "byte \(place)") { try await check() }
            try file.write(old, at: place, in: whole)
        }
        try await check()
    }

    /// Gives `work` a volume on an image of its own, as on another drive.
    private func onAnotherDrive(in folder: URL, _ work: (URL) async throws -> Void) async throws {
        let size: Int64 = 1 << 30, partition = PartitionTable.Partition(name: "Other", type: DriveLayout.Kind.apfs, start: Self.mebibyte, size: size - 2 * Self.mebibyte), file = try DriveFile(creating: folder.appending(path: "other.img"), size: size), tools = tools(folder)
        try file.write(PartitionTable(size: size, sector: 512, partitions: [partition]))
        try file.finish()
        try await AttachedImage.opened(file.url, readOnly: false, tools: tools) { image in
            try await tools.run(["/sbin/newfs_apfs", "-v", "Other", "/dev/" + image.partition(1)], or: "newfs_apfs")
            var container: String?
            for _ in 0..<20 where container == nil {
                container = try await AttachedImage.plist(tools.read(["/usr/sbin/diskutil", "info", "-plist", image.partition(1)], or: "diskutil"))?["APFSContainerReference"] as? String
                if container == nil { try await Task.sleep(for: .seconds(1)) }
            }
            let volume = try #require(container) + "s1"
            try await image.mounted(volume, work)
        }
    }

    /// One of macOS's two numbers can be 0 there. Then no image could be saved on such a drive.
    @Test func roomOnAnotherDrive() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let here = try #require(try DriveImage.freeRoom(in: folder))
        #expect(here > 0)
        try await onAnotherDrive(in: folder) { volume in
            let free = try #require(try DriveImage.freeRoom(in: volume))
            #expect(free > 1 << 29)
        }
    }

    /// Another program has a file on the image open and doesn't let go. The image must not stay attached.
    @Test func anOpenFileDoesNotKeepIt() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        var held: Int32 = -1; defer { if held >= 0 { close(held) } }
        await #expect(throws: (any Error).self) {
            try await onAnotherDrive(in: folder) { volume in held = open(volume.appending(path: "a").path, O_CREAT | O_RDWR, 0o600) }
        }
        #expect(held >= 0)
        #expect(!String(decoding: Tool.run("/usr/bin/hdiutil", ["info"]) ?? Data(), as: UTF8.self).contains(folder.lastPathComponent))
    }

    // MARK: The whole

    private func parts(in folder: URL) throws -> InstallerParts {
        let recovery = folder.appending(path: "recovery.img"), package = folder.appending(path: "package.pkg")
        try (noise(3 << 20) + Data(count: 2 << 20) + noise(67 * 512)).write(to: recovery)
        try noise(20_000_003).write(to: package)
        return InstallerParts(build: "25G450", startImage: noise(3_000_001), recoveryImage: noise(2_000_003), recoveryDisk: recovery, installerPackage: package, restoreVersion: Data("Apple’s version file, as it is".utf8), firmwareFiles: ["board-with-a-long-name.dtb": noise(70_000), "overlays/one.dtbo": noise(300)], setupPackage: noise(100_000))
    }

    private func tools(_ folder: URL) -> DiskTools { DiskTools(log: folder.appending(path: "log")) }

    /// Makes one from beginning to end, and lets macOS look at it.
    @Test(arguments: [SettingsPlace.chip, .partition]) func wholeImage(place: SettingsPlace) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        var parts = try parts(in: folder); parts.settings = place
        // One of the two with a Wi-Fi network
        parts.wifiFile = place == .partition ? Data("Home\nkey\n".utf8) : nil
        let url = folder.appending(path: "drive.img"), layout = try DriveLayout(size: 128_035_676_160, settings: place)
        let image = try await DriveImage.make(parts, size: layout.table.size, at: url, tools: tools(folder)) { _, share in #expect((0...1).contains(share)) }
        await #expect(throws: (any Error).self) { _ = try await DriveImage.make(parts, size: layout.table.size, at: url, tools: tools(folder)) { _, _ in } }
        #expect(try #require(url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) < 200 << 20)

        let file = try DriveFile(url)
        func names(_ partition: PartitionTable.Partition) throws -> [String] { try APFSContainer(file, at: partition).volumes.map { "\($0.name) \(String($0.role, radix: 16)) \($0.files) \($0.folders) \($0.isEncrypted)" } }
        #expect(try names(layout.bootContainer) == ["iSCPreboot 10 2 2 false", "xART 100 0 0 false", "Hardware 140 0 0 false", "Recovery 4 0 0 false"])
        #expect(try APFSContainer(file, at: layout.bootContainer).maximum == 4)
        // Beside the ticket: Apple's start page reads it there
        #expect(try file.read(Int(layout.bootContainer.size), at: layout.bootContainer.start).range(of: try #require(parts.restoreVersion)) != nil)
        #expect(try names(layout.macOS) == ["Macintosh HD 0 0 0 false", "\(InstallSource.volumeName) 0 1 0 false"])
        #expect(try names(layout.recovery) == ["Recovery 4 0 0 false"])
        if let settings = layout.settings {
            let store = try file.read(SettingsStore.size, at: settings.start)
            #expect(SettingsStore.isNew(store))
            for place in [0, SettingsStore.marks[0] + 45, SettingsStore.marks[1] + 16] {
                var changed = store
                changed[place] ^= 1
                #expect(!SettingsStore.isNew(changed), "changed at \(place)")
            }
        }
        let handle = try FileHandle(forReadingFrom: url)
        #expect(try await RecoveryPartition.check(handle, at: layout.recoveryImage.start, size: layout.recoveryImage.size, disk: parts.recoveryDisk) == 5 << 20 + 67 * 512)

        #expect(image.manifest.size == layout.table.size && image.manifest.stretches.last?.end == layout.table.size && image.manifest.stretches.first?.count == Self.mebibyte)
        #expect(try DriveManifest(file, sector: 512, complete: layout.complete) == image.manifest)
        for range in layout.complete {
            let covered = image.manifest.stretches.map { max(0, min($0.end, range.upperBound) - max($0.offset, range.lowerBound)) }.reduce(0, +)
            #expect(covered == range.upperBound - range.lowerBound)
        }

        let attached = try await AttachedImage.attach(url, readOnly: true, tools: tools(folder))
        do {
            let list = String(decoding: Tool.run("/usr/sbin/diskutil", ["list", attached.disk]) ?? Data(), as: UTF8.self)
            for word in ["GUID_partition_scheme", "Apple_APFS_ISC", "EFI FIRMWARE", "50495245-434F-5645-5259-494D41474531", "Apple_APFS_Recovery"] { #expect(list.contains(word), "\(word) in \(list)") }
            #expect(Tool.run("/sbin/fsck_msdos", ["-n", "/dev/r" + attached.partition(2)]) != nil)
            if place == .partition { #expect(list.contains("DDD47AC9-C75D-45FE-A2A2-D4783A985CAE")) }
            for number in [layout.bootContainer, layout.macOS, layout.recovery].map(layout.number) { #expect(Tool.run("/sbin/fsck_apfs", ["-n", "/dev/r" + attached.partition(number)]) != nil) }
            try await attached.mounted(attached.partition(2), readOnly: true) { volume in
                let sum = SHA256.hash(data: parts.setupPackage).map { String(format: "%02x", $0) }.joined()
                let files = parts.firmwareFiles.merging(["config.txt": Data(DriveImage.boardConfiguration.utf8), Loader.settingsFile: Loader.settingsFileContents(place), "macos.img": parts.startImage, "recovery.img": try #require(parts.recoveryImage), "pitaya-setup/package.tgz": parts.setupPackage,
                                                         "pitaya-setup/SHA256": Data("\(sum)  package.tgz\n".utf8)]) { $1 }
                for (path, contents) in files { #expect((try? Data(contentsOf: volume.appending(path: path))) == contents, "\(path)") }
                    #expect((try? Data(contentsOf: volume.appending(path: FirstSettings.wifiPath))) == parts.wifiFile)
                #expect((try? FileManager.default.subpathsOfDirectory(atPath: volume.path))?.count == files.count + 2 + (parts.wifiFile == nil ? 0 : 1), "nothing else but two folders")
            }
        } catch {
            try? await attached.detach()
            throw error
        }
        try await attached.detach()
    }

    /// Wherever it is cancelled, no drive stays attached and no file is left.
    @Test(arguments: ["Making the volumes", "Copying Apple’s installer", "Checking the disk image"]) func cancelLeavesNothing(moment: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let parts = try parts(in: folder), url = folder.appending(path: "drive.img"), tools = tools(folder)
        let (steps, continuation) = AsyncStream.makeStream(of: String.self)
        let task = Task {
            // Else the loop below would wait for ever if the image fails before that moment
            defer { continuation.finish() }
            return try await DriveImage.make(parts, size: 128_035_676_160, at: url, tools: tools) { step, _ in continuation.yield(step) }
        }
        var isThere = false
        for await step in steps where step == moment { isThere = true; break }
        task.cancel()
        let result = await task.result
        #expect(isThere, "it ended before that: \(result), \((try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8))?.suffix(700) ?? "")")
        #expect(throws: (any Error).self) { _ = try result.get() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!String(decoding: Tool.run("/usr/bin/hdiutil", ["info"]) ?? Data(), as: UTF8.self).contains(folder.lastPathComponent))
    }

    /// diskutil fails now and then on a busy Mac. Not everything is tried again: a cancelled build ends at once.
    @Test func containersAreTriedAgain() async throws {
        var tries = 0
        try await APFSContainers.patiently(pause: .zero) { tries += 1; if tries < 3 { throw AttachedImage.Failure(errorDescription: "busy") } }
        #expect(tries == 3)
        tries = 0
        await #expect(throws: AttachedImage.Failure.self) { try await APFSContainers.patiently(pause: .zero) { tries += 1; throw AttachedImage.Failure(errorDescription: "broken") } }
        #expect(tries == 3)
        tries = 0
        await #expect(throws: CancellationError.self) { try await APFSContainers.patiently(pause: .zero) { tries += 1; throw CancellationError() } }
        #expect(tries == 1)
    }

    /// A folder in place of the package can be opened, but not read: a failure in the middle, when the image is attached.
    @Test func failureLeavesNothing() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let good = try parts(in: folder), url = folder.appending(path: "drive.img")
        let parts = InstallerParts(build: good.build, startImage: good.startImage, recoveryDisk: good.recoveryDisk, installerPackage: folder, firmwareFiles: good.firmwareFiles, setupPackage: good.setupPackage)
        await #expect(throws: APFSContainers.Failure.self) { _ = try await DriveImage.make(parts, size: 128_035_676_160, at: url, tools: tools(folder)) { _, _ in } }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!String(decoding: Tool.run("/usr/bin/hdiutil", ["info"]) ?? Data(), as: UTF8.self).contains(folder.lastPathComponent))
    }
}

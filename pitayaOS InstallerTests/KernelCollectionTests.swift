import Foundation
import Testing
@testable import pitayaOS_Installer

/// All of it is made up: small files that only look like Apple's.
struct KernelCollectionTests {
    private func number<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private func big<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    private func id(_ number: UInt8) -> UUID { UUID(uuid: (number, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)) }

    private func program(_ uuid: UUID, kind: UInt32 = 11, processor: UInt32 = 0x0100_000C, commands: [Data] = []) -> Data {
        let all = [number(UInt32(0x1B)) + number(UInt32(24)) + withUnsafeBytes(of: uuid.uuid) { Data($0) }] + commands
        let head: [UInt32] = [0xFEED_FACF, processor, 0, kind, UInt32(all.count), UInt32(all.reduce(0) { $0 + $1.count }), 0, 0]
        return head.reduce(Data()) { $0 + number($1) } + all.reduce(Data(), +)
    }

    private func fat(_ parts: [(kind: UInt32, program: Data)], isWide: Bool) -> Data {
        var table = big(UInt32(isWide ? 0xCAFE_BABF : 0xCAFE_BABE)) + big(UInt32(parts.count)), body = Data()
        for part in parts {
            let at = 4096 + body.count
            table += big(part.kind) + big(UInt32(2)) + (isWide ? big(UInt64(at)) + big(UInt64(part.program.count)) + big(UInt32(0)) + big(UInt32(0)) : big(UInt32(at)) + big(UInt32(part.program.count)) + big(UInt32(0)))
            body += part.program
        }
        return table + Data(count: 4096 - table.count) + body
    }

    private struct Kext {
        var name: String, uuid: UUID?, version = "1.0", more: [String: Any] = [:]
        var info: [String: Any] { more.merging(["CFBundleIdentifier": name, "CFBundleVersion": version]) { $1 } }
    }

    private func collection(kernel: UUID, _ kexts: [Kext], text: String = "") throws -> Data {
        let programs = [("com.apple.kernel", kernel)] + kexts.compactMap { kext in kext.uuid.map { (kext.name, $0) } }
        let list = try PropertyListSerialization.data(fromPropertyList: ["_PrelinkInfoDictionary": kexts.map(\.info)], format: .xml, options: 0) + Data(count: 100)
        func commands(_ start: Int) -> [Data] {
            programs.enumerated().map { index, program in
                let name = Data(program.0.utf8) + Data(count: 8 - program.0.utf8.count % 8)
                return number(UInt32(0x8000_0035)) + number(UInt32(32 + name.count)) + number(UInt64(0)) + number(UInt64(start + index * 56)) + number(UInt32(32)) + number(UInt32(0)) + name
            } + [number(UInt32(0x19)) + number(UInt32(72)) + Data("__PRELINK_INFO".utf8) + Data(count: 2 + 16) + number(UInt64(start + programs.count * 56)) + number(UInt64(list.count)) + Data(count: 16)]
        }
        let start = program(id(0), kind: 12, commands: commands(0)).count
        return program(id(0), kind: 12, commands: commands(start)) + programs.reduce(Data()) { $0 + program($1.1) } + list + Data(text.utf8)
    }

    private func withFolder(_ work: (URL) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try work(folder)
    }

    private func write(_ kext: Kext, to folder: URL, isFlat: Bool = false, development: UUID? = nil) throws {
        let place = isFlat ? folder : folder.appending(path: "Contents"), programs = isFlat ? place : place.appending(path: "MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        var info = kext.info
        if let uuid = kext.uuid {
            info["CFBundleExecutable"] = "Program"
            try fat([(0x0100_0007, program(id(255), processor: 0x0100_0007)), (0x0100_000C, program(uuid))], isWide: false).write(to: programs.appending(path: "Program"))
            if let development { try program(development).write(to: programs.appending(path: "Program_development")) }
        }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: place.appending(path: "Info.plist"))
    }

    private func write(_ kexts: [Kext], to folder: URL) throws -> [KernelCollection.Own] {
        try kexts.map { kext in
            let place = folder.appending(path: "\(UUID().uuidString).kext")
            try write(kext, to: place)
            return try .init(place)
        }
    }

    /// Kexts 10 to 16, a flat one with a second program for development, one with a plug-in, and a part of the kernel.
    private func makeKit(in folder: URL, build: String = "99Z1", without: String? = nil) throws -> URL {
        let kit = folder.appending(path: "Kit.kdk"), extensions = kit.appending(path: "System/Library/Extensions"), core = kit.appending(path: "System/Library/CoreServices")
        try FileManager.default.createDirectory(at: core, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .xml, options: 0).write(to: core.appending(path: "SystemVersion.plist"))
        for (index, name) in ["IOPCIFamily", "IONVMeFamily", "IOStorageFamily", "IONetworkingFamily", "IOUSBHostFamily", "IOSerialFamily", "corecrypto"].enumerated() where name != without {
            try write(Kext(name: name == "corecrypto" ? "com.apple.kec.corecrypto" : "com.apple.iokit.\(name)", uuid: id(UInt8(10 + index))), to: extensions.appending(path: "\(name).kext"))
        }
        try write(Kext(name: "com.apple.flat", uuid: id(20)), to: extensions.appending(path: "Flat.kext"), isFlat: true, development: id(21))
        try write(Kext(name: "com.apple.plugin", uuid: nil), to: extensions.appending(path: "IOUSBHostFamily.kext/Contents/PlugIns/PlugIn.kext"))
        try write(Kext(name: "com.apple.kpi.bsd", uuid: nil), to: extensions.appending(path: "System.kext/PlugIns/BSDKernel.kext"), isFlat: true)
        return kit
    }

    private func message(_ work: () throws -> Void) -> String {
        do { try work(); return "" } catch { return error.localizedDescription }
    }

    // MARK: Programs

    @Test func kernelIsMarked() throws {
        let kernel = program(id(1), kind: 2), marked = try KernelCollection.markedARM64e(kernel)
        #expect(marked.read(UInt32.self, at: 8) == 0xC000_0002 && marked.prefix(8) == kernel.prefix(8) && marked.dropFirst(12) == kernel.dropFirst(12))
        #expect(throws: (any Error).self) { _ = try KernelCollection.markedARM64e(Data(count: 100)) }
        #expect(throws: (any Error).self) { _ = try KernelCollection.markedARM64e(kernel.prefix(10)) }
    }

    @Test func everyListOfSymbolsIsRenamed() throws {
        let old = Data("__symbolsets\0\0\0\0__LINKINFO".utf8), new = Data("__notheeded\0\0\0\0\0__LINKINFO".utf8), rest = Data(count: 6)
        try withFolder { folder in
            let file = folder.appending(path: "program")
            for places in 1...2 {
                func contents(_ name: Data) -> Data { (0..<places).reduce(Data("begin".utf8)) { data, _ in data + name + rest + Data("between".utf8) } }
                try contents(old).write(to: file)
                try KernelCollection.openPCIFamily(file)
                try #expect(Data(contentsOf: file) == contents(new))
            }
            #expect(throws: (any Error).self) { try KernelCollection.openPCIFamily(file) }
        }
    }

    @Test func identifiersOfPrograms() {
        let one = program(id(1)), two = program(id(2))
        #expect(KernelCollection.Program.uuids(in: one) == [id(1)])
        for isWide in [false, true] {
            let both = fat([(0x0100_0007, program(id(255), processor: 0x0100_0007)), (0x0100_000C, one), (0x0100_000C, two)], isWide: isWide)
            #expect(KernelCollection.Program.uuids(in: both) == [id(1), id(2)])
            for cut in 0..<both.count { #expect(KernelCollection.Program.uuids(in: both.prefix(cut)).count < 2) }
            for at in stride(from: 0, to: 80, by: 4) {
                var damaged = both
                damaged.write(UInt32.max, at: at)
                #expect(KernelCollection.Program.uuids(in: damaged).isSubset(of: [id(1), id(2)]))
            }
        }
        #expect(KernelCollection.Program.uuids(in: Data()).isEmpty && KernelCollection.Program.uuids(in: Data(repeating: 255, count: 500)).isEmpty)
        #expect(KernelCollection.Program.uuids(of: URL(filePath: "/nowhere/at all")).isEmpty)
    }

    // MARK: The finished file

    @Test func readsACollection() throws {
        let data = try collection(kernel: id(9), [Kext(name: "com.a", uuid: id(1), version: "2.5"), Kext(name: "com.b", uuid: nil)], text: "PitayaSecretsRecords")
        let contents = try KernelCollection.Contents(data)
        #expect(contents.kernel == id(9) && Set(contents.kexts.keys) == ["com.a", "com.b"])
        #expect(contents.kexts["com.a"]?.program == id(1) && contents.kexts["com.a"]?.version == "2.5" && contents.kexts["com.b"]?.program == nil)
        #expect(contents.holds("PitayaSecretsRecords") && !contents.holds("PitayaSecretsRecordz"))
        // Also as a part of other data
        try #expect(KernelCollection.Contents((Data(count: 5) + data).dropFirst(5)).kexts.count == 2)
        try withFolder { folder in
            let file = folder.appending(path: "collection")
            try data.write(to: file)
            #expect(KernelCollection.contents(of: file) == ["com.a", "com.b"])
            #expect(KernelCollection.contents(of: folder.appending(path: "nothing")).isEmpty)
        }
    }

    /// An error is right, other contents are too. Only it must not end the app.
    @Test func damagedCollections() throws {
        let data = try collection(kernel: id(9), [Kext(name: "com.a", uuid: id(1))])
        for cut in stride(from: 0, to: data.count - 120, by: 3) { #expect(throws: (any Error).self) { _ = try KernelCollection.Contents(data.prefix(cut)) } }
        for at in 0..<min(data.count, 600) {
            for value: UInt64 in [0, 1, 0x7FFF_FFFF_FFFF_FFFF, .max] {
                var damaged = data
                damaged.write(value, at: at)
                _ = try? KernelCollection.Contents(damaged)
            }
        }
    }

    /// Names of functions have such words in them, too.
    @Test func argumentsAreWholeWords() throws {
        let made = try KernelCollection.Contents(collection(kernel: id(9), [Kext(name: "a", uuid: id(1))], text: "x\0loaded_trust_caches\0-bsdmgroot-ramdisk\0root_seal\0y"))
        #expect(made.asksFor("root_seal") && !made.asksFor("trust_caches") && !made.asksFor("-bsdmgroot") && made.asksFor("-bsdmgroot-ramdisk"))
        #expect(made.holds("trust_caches"))
    }

    @Test func whatIsNeededMayComeAlong() throws {
        let made = try KernelCollection.Contents(collection(kernel: id(9), [
            Kext(name: "a", uuid: id(1), more: ["OSBundleLibraries": ["b": "1"]]), Kext(name: "b", uuid: id(2), more: ["OSBundleLibraries_arm64e": ["c": "1", "a": "1"]]), Kext(name: "c", uuid: nil), Kext(name: "d", uuid: nil)]))
        #expect(made.notNeeded(by: ["a"]) == ["d"] && made.notNeeded(by: ["c", "d"]) == ["a", "b"])
    }

    @Test func onlyWhatWasAskedForPasses() throws {
        try withFolder { folder in
            let kit = try KernelCollection.Kit(makeKit(in: folder), build: "99Z1"), kernel = folder.appending(path: "kernel")
            try program(id(9), kind: 2).write(to: kernel)
            let flat = Kext(name: "com.apple.flat", uuid: id(21)), usb = Kext(name: "com.apple.iokit.IOUSBHostFamily", uuid: id(14)), plugIn = Kext(name: "com.apple.plugin", uuid: nil), part = Kext(name: "com.apple.kpi.bsd", uuid: nil)
            let mine = Kext(name: "io.xcr.Mine", uuid: id(30)), own = try write([mine], to: folder)
            func result(_ kexts: [Kext], wanted: Set<String>, kernel uuid: UUID? = nil, installer: Bool = true) throws -> String {
                let made = try KernelCollection.Contents(collection(kernel: uuid ?? id(9), kexts))
                return message { try KernelCollection.check(made, wanted: wanted, own: own, kit: kit, kernel: kernel, isForInstaller: installer) }
            }
            let names: Set = [flat.name, usb.name, plugIn.name, mine.name], all = [flat, usb, plugIn, part, mine]
            try #expect(result(all, wanted: names) == "")
            try #expect(result([Kext(name: flat.name, uuid: id(20))] + all.dropFirst(), wanted: names) == "")   // the usual program
            try #expect(result(all, wanted: names, kernel: id(8)).contains("another kernel"))
            try #expect(result(all, wanted: names.union(["com.apple.x"])).contains("com.apple.x"))
            try #expect(result(all, wanted: names.subtracting([plugIn.name])).contains("wasn’t asked for: com.apple.plugin"))
            try #expect(result(all, wanted: names.subtracting([plugIn.name]), installer: false).contains("wasn’t asked for: com.apple.plugin"))
            // Another program, none at all, one too many, and another version: all of that is of another kit
            for wrong in [Kext(name: flat.name, uuid: id(22)), Kext(name: flat.name, uuid: nil), Kext(name: flat.name, uuid: id(21), version: "2.0")] { try #expect(result([wrong] + all.dropFirst(), wanted: names).contains("1 of Apple’s kexts")) }
            try #expect(result([flat, usb, Kext(name: plugIn.name, uuid: id(23)), part, mine], wanted: names).contains("1 of Apple’s kexts"))
            try #expect(result([flat, usb, plugIn, part, Kext(name: mine.name, uuid: id(31))], wanted: names).contains("io.xcr.Mine in it isn’t the one"))
            // Whether it was asked for or not
            for installer in [true, false] {
                #expect(message { try KernelCollection.check(.init(collection(kernel: id(9), all)), wanted: names, own: own, kit: kit, kernel: kernel, isForInstaller: installer, leftOut: [plugIn.name, "com.apple.other"]) }.contains("com.apple.plugin came along"))
                #expect(message { try KernelCollection.check(.init(collection(kernel: id(9), all)), wanted: names, own: own, kit: kit, kernel: kernel, isForInstaller: installer, leftOut: ["com.apple.other"]) } == "")
            }
            // A home folder's path must not get onto a drive for others
            let path = [flat, usb, plugIn, part, Kext(name: mine.name, uuid: mine.uuid, more: ["_PrelinkBundlePath": "/Users/somebody/Mine.kext"])]
            try #expect(result(path, wanted: names).contains("home folder") && result(path, wanted: names, installer: false) == "")
        }
    }

    /// Three older kernels let an installation go through, and then macOS never started.
    @Test func kernelHasToStartAnInstalledMacOS() throws {
        let mark = "launchd: the shared cache is %s\n", hides = "('chosen', 'defaults', 'options')", presets = "trust caches: accepted from the boot loader, and later", newer = "not there, and no cryptex can be"
        for (texts, isGood) in [([], true), ([hides], false), ([presets], false), ([hides, presets], false), ([hides, presets, mark], true), ([mark, newer], true)] as [([String], Bool)] {
            try withFolder { folder in
                let kit = try KernelCollection.Kit(makeKit(in: folder), build: "99Z1"), kernel = folder.appending(path: "kernel"), kext = Kext(name: "io.xcr.Mine", uuid: id(30))
                try program(id(9), kind: 2).write(to: kernel)
                let own = try write([kext], to: folder), made = try KernelCollection.Contents(collection(kernel: id(9), [kext], text: texts.joined(separator: "\0")))
                #expect(made.startsAnInstalledMacOS == isGood && made.findsTheLibraries == texts.contains(mark) && made.startsTheInstaller == texts.contains(newer))
                #expect(message { try KernelCollection.check(made, wanted: [kext.name], own: own, kit: kit, kernel: kernel, isForInstaller: true) }.contains("Choose another version of xnu") == !isGood)
                #expect(message { try KernelCollection.check(made, wanted: [kext.name], own: own, kit: kit, kernel: kernel, isForInstaller: false) } == "")
            }
        }
    }

    @Test func driversAreAskedForTheirMarks() throws {
        try withFolder { folder in
            let kit = try KernelCollection.Kit(makeKit(in: folder), build: "99Z1"), kernel = folder.appending(path: "kernel")
            try program(id(9), kind: 2).write(to: kernel)
            func result(_ kext: Kext, text: String = "") throws -> String {
                let own = try write([kext], to: folder), made = try KernelCollection.Contents(collection(kernel: id(9), [kext], text: text))
                return message { try KernelCollection.check(made, wanted: [kext.name], own: own, kit: kit, kernel: kernel, isForInstaller: true) }
            }
            let secrets = Kext(name: KernelCollection.secrets, uuid: id(40), version: "1.0.1")
            try #expect(result(secrets, text: "PitayaSecretsRecords") == "" && result(secrets).contains("isn’t PitayaSecrets"))
            func drive(_ version: String, _ more: [String: Any]) -> Kext { Kext(name: KernelCollection.nvme, uuid: id(41), version: version, more: ["IOKitPersonalities": ["Drive": more.merging(["IOClass": "BroadcomBCM2712NVMe"]) { $1 }]]) }
            try #expect(result(drive("1.0.0d12", ["AppleNANDStatus": "Ready"])) == "" && result(drive("1.0.0d15", [:])) == "")
            try #expect(result(drive("1.0.0d14", [:])).contains("ready"))
            try #expect(result(drive("1.0.0d12", ["AppleNANDStatus": "Ready", "IOPrimaryDriverTerminateOptions": true])).contains("ready"))
        }
    }

    // MARK: What goes in

    @Test func kitHasToFitAndBeComplete() throws {
        try withFolder { folder in
            let kit = try KernelCollection.Kit(makeKit(in: folder), build: "99Z1")
            #expect(kit.kexts["com.apple.flat"]?.first?.programs.map { KernelCollection.Program.uuids(of: $0) } == [[id(20)], [id(21)]])
            #expect(kit.kexts["com.apple.plugin"]?.first?.folder.lastPathComponent == "IOUSBHostFamily.kext")
            #expect(kit.isKernel("com.apple.kpi.bsd") && !kit.isKernel("com.apple.flat"))
            let owner = message { try kit.checkOwner() }, other = message { _ = try KernelCollection.Kit(kit.extensions, build: "99Z1") }
            #expect(owner.contains("doesn’t belong to the system") && other.contains("isn’t a complete"))
        }
        try withFolder { folder in
            let kit = try makeKit(in: folder, build: "98Z1"), text = message { _ = try KernelCollection.Kit(kit, build: "99Z1") }
            #expect(text.contains("98Z1"))
        }
        try withFolder { folder in
            let kit = try makeKit(in: folder, without: "IOSerialFamily"), text = message { _ = try KernelCollection.Kit(kit, build: "99Z1") }
            #expect(text.contains("IOSerialFamily isn’t among them"))
        }
    }

    /// Without its guard, or with an older one of the three, the decoder does nothing or shows wrong pictures.
    @Test func filmsNeedTheirThreeDrivers() throws {
        let versions = ["HEVC": "1.0.0d4", "IOMMU": "1.0.0d3", "Watchdog": "1.0.0d5"]
        func result(_ versions: [String: String], guarded: Bool = true) throws -> String {
            var text = ""
            try withFolder { folder in
                let own = try versions.sorted(by: { $0.key < $1.key }).map { name, version in
                    let place = folder.appending(path: "\(name).kext"), program = place.appending(path: "Contents/MacOS/Program")
                    try write(Kext(name: "io.xcr.BroadcomBCM2712\(name)", uuid: id(1), version: version), to: place)
                    if name == "Watchdog", guarded { try (Data(contentsOf: program) + Data("bcm2712-guard".utf8)).write(to: program) }
                    return try KernelCollection.Own(place)
                }
                text = message { try KernelCollection.check(own, appleKexts: [], isForInstaller: false) }
            }
            return text
        }
        try #expect(result(versions) == "" && result(versions.mapValues { _ in "1.0" }) == "", "a finished version is newer than every draft")
        for (name, older) in ["HEVC": "1.0.0d3", "IOMMU": "1.0.0d2", "Watchdog": "1.0.0d3"] {
            try #expect(result(versions.merging([name: older]) { $1 }).contains("films need io.xcr.BroadcomBCM2712\(name)"))
            if name != "HEVC" { try #expect(result(versions.filter { $0.key != name }).contains("needs io.xcr.BroadcomBCM2712\(name)")) }
        }
        try #expect(result(versions, guarded: false).contains("no guard") && result(["Watchdog": "1.0.0d3"], guarded: false) == "")
    }

    @Test func kextsThatDoNotBelongTogether() throws {
        func driver(_ name: String, _ version: String = "1.0", for part: Any? = nil) -> Kext { Kext(name: name, uuid: nil, version: version, more: ["IOKitPersonalities": ["X": part.map { ["IONameMatch": $0] } ?? [:]]]) }
        let watchdog = driver("io.xcr.BroadcomBCM2712Watchdog", for: "brcm,bcm2712-pm"), other = driver("com.example.Watchdog", for: ["x", "brcm,bcm2712-pm"])
        let drive = [driver(KernelCollection.pcie), driver(KernelCollection.nvme, "1.0.0d14"), driver(KernelCollection.stubs)], secrets = driver(KernelCollection.secrets), disk = driver("io.xcr.PitayaMemoryDisk"), full = drive + [watchdog, secrets, disk]
        let apple = ["com.apple.iokit.IOHIDEventDriver", "com.apple.AppleEmbeddedSimpleSPINORFlasher", "com.apple.driver.AppleMobileApNonce", "com.apple.driver.DiskImages", "com.apple.driver.AppleVPKeyStore", "com.apple.iokit.IOCDStorageFamily"]
        let usbDrives = ["com.apple.iokit.IOUSBMassStorageDriver", "com.apple.iokit.IOSCSIArchitectureModelFamily", "com.apple.driver.AppleUSBCardReader", "com.apple.driver.AppleUSBODD"]
        try withFolder { folder in
            func result(_ kexts: [Kext], _ apple: [String] = [], installer: Bool = false) throws -> String {
                let own = try write(kexts, to: folder)
                return message { try KernelCollection.check(own, appleKexts: apple, isForInstaller: installer) }
            }
            try #expect(result(full, apple, installer: true) == "")
            try #expect(result(drive + [watchdog, secrets], apple, installer: true).contains("no driver for Recovery’s disk"))
            let smc = driver("io.xcr.PitayaSMC")
            try #expect(result([smc]).contains("needs com.apple.driver.AppleSMC") && result([smc], ["com.apple.driver.AppleSMC"]) == "")
            for other in ["com.apple.driver.AppleSmartBatteryManager", "com.apple.private.KextAudit"] {
                try #expect(result([smc], ["com.apple.driver.AppleSMC", other]).contains("\(other) can’t be used") && result([], [other]) == "")
            }
            // Two collections: that for every day has the drivers for other drives and not Recovery's disk, the other one the other way round
            func part(_ part: MacOSFile.KernelPart, _ kexts: [Kext], _ apple: [String]) throws -> String {
                let own = try write(kexts, to: folder)
                return message { try KernelCollection.check(own, appleKexts: apple, isForInstaller: true, part: part) }
            }
            let everyday = drive + [watchdog, secrets]
            try #expect(part(.everyday, everyday, apple + usbDrives) == "" && part(.recovery, full, apple) == "")
            try #expect(part(.everyday, full, apple).contains("io.xcr.PitayaMemoryDisk is for Recovery only") && part(.recovery, everyday, apple).contains("no driver for Recovery’s disk"))
            try #expect(part(.recovery, full, apple + [usbDrives[0]]).contains("must not be in it"))
            // The slot for SD cards is for every day only: the board may start from the card in it
            let card = driver(KernelCollection.card, "1.0.0d16")
            try #expect(part(.everyday, everyday + [card], apple) == "" && part(.recovery, full + [card], apple).contains("SDHCI must not be in it") && result(full + [card], apple, installer: true).contains("SDHCI must not be in it"))
            try #expect(part(.everyday, everyday + [driver(KernelCollection.card, "1.0.0d15")], apple).contains("1.0.0d16 or newer"))
            // Beside macOS itself, drivers for other drives are welcome, and a watchdog's is not demanded
            try #expect(result(drive, usbDrives) == "" && result([]) == "" && result(full, apple, installer: true) == "")
            for name in usbDrives { try #expect(result(full, apple + [name], installer: true).contains("\(name) must not be in it")) }
            try #expect(result([drive[0], drive[2]]).contains("needs \(KernelCollection.nvme)") && result([drive[0], drive[1]]).contains("needs \(KernelCollection.stubs)"))
            try #expect(result([watchdog, other]).contains("Only one") && result(drive + [secrets, disk], apple, installer: true).contains("no driver for the watchdog"))
            try #expect(result([driver("io.xcr.RaspberryPiRP1XHCI"), driver("io.xcr.RP1XHCI")]).contains("old and its new name") && result([driver("io.xcr.RaspberryPiRP1"), driver("io.xcr.RP1XHCI")]) == "")
            try #expect(result([watchdog, watchdog]).contains("twice"))
            try #expect(result(drive, ["com.apple.driver.AppleVPKeyStore"]).contains("needs PitayaSecrets"))
            try #expect(result([driver("io.xcr.PitayaSetup")]).contains("needs com.apple.filesystems.msdosfs") && result([driver("io.xcr.PitayaSetup")], ["com.apple.filesystems.msdosfs"]) == "")
            try #expect(result([watchdog, secrets, disk], apple, installer: true).contains("no driver for the drive"))
            try #expect(result([drive[0], driver(KernelCollection.nvme, "1.0.0d10"), drive[2], watchdog, secrets, disk], apple, installer: true).contains("1.0.0d10"))
            for (index, name) in apple.enumerated() where index < 5 { try #expect(result(full, apple.filter { $0 != name }, installer: true).contains("\(name) is missing")) }
        }
    }

    @Test(arguments: [("1.0.0d10", false), ("1.0.0d11", false), ("1.0.0d12", true), ("1.0.0d13", true), ("1.0.0d14", true), ("1.0.0d15", false), ("1.0.0d120", false), ("1.0.0", false), ("1.1.0d12", false)])
    func onlySomeDriversNeedTheMark(version: String, needsIt: Bool) throws {
        try withFolder { folder in
            let entry: [String: Any] = ["IOClass": "BroadcomBCM2712NVMe", "IOPrimaryDriverTerminateOptions": true, "IOProbeScore": 2000], other = ["IOClass": "BroadcomBCM2712NVMeRefused"]
            try write(Kext(name: KernelCollection.nvme, uuid: nil, version: version, more: ["IOKitPersonalities": ["A": entry, "B": other]]), to: folder)
            let plist = folder.appending(path: "Contents/Info.plist"), before = try Data(contentsOf: plist)
            try KernelCollection.sayThatTheDriveIsReady(plist)
            let all = try #require(KernelCollection.properties(plist)?["IOKitPersonalities"] as? [String: [String: Any]]), drive = try #require(all["A"])
            #expect(drive["AppleNANDStatus"] as? String == (needsIt ? "Ready" : nil) && (drive["IOPrimaryDriverTerminateOptions"] == nil) == needsIt && drive["IOProbeScore"] as? Int == 2000)
            #expect(all["B"]?.count == 1)
            if !needsIt { try #expect(Data(contentsOf: plist) == before) }
        }
    }

    @Test func everybodyMayReadTheCopies() throws {
        try withFolder { folder in
            let manager = FileManager.default, inner = folder.appending(path: "a.kext/Contents"), file = inner.appending(path: "file"), tool = inner.appending(path: "tool")
            try manager.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data(count: 1000).write(to: file); try Data(count: 24).write(to: tool)
            try manager.createSymbolicLink(at: inner.appending(path: "link"), withDestinationURL: URL(filePath: "/nowhere"))
            func mode(_ url: URL) throws -> Int { try #require(manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) }
            for (url, mode) in [(file, 0o400), (tool, 0o700), (inner, 0o700)] { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
            try #expect(KernelCollection.letEverybodyRead(folder) == 1024)
            try #expect(mode(file) == 0o644 && mode(tool) == 0o755 && mode(inner) == 0o755)
        }
    }

    /// macOS itself says whose the files are.
    @Test func filesOnTheImageBelongToRoot() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), files = folder.appending(path: "files"), mount = folder.appending(path: "mount"), image = folder.appending(path: "image.dmg")
        for folder in [files.appending(path: "a.kext/Contents"), mount] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<100 { try Data("\(index)".utf8).write(to: files.appending(path: "a.kext/Contents/file \(index)")) }
        try #require(Tool.run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "21m", "-fs", "HFS+", "-layout", "NONE", "-volname", "kexts", "-srcfolder", files.path, "-format", "UDRW", image.path]) != nil)
        var volume = try Data(contentsOf: image)
        try HFSVolume.giveToRoot(&volume)
        try volume.write(to: image)
        for at in stride(from: 1024, to: 1024 + 512, by: 4) {
            var damaged = volume
            damaged.write(UInt32.max, at: at)
            try? HFSVolume.giveToRoot(&damaged)
        }
        let tools = DiskTools(log: folder.appending(path: "log")), attached = try await AttachedImage.attach(image, readOnly: true, owners: true, tools: tools)
        var owners = Set<Int>()
        do {
            try await tools.run(["/usr/sbin/diskutil", "mount", "readOnly", "nobrowse", "-mountOptions", "owners", "-mountPoint", mount.path, attached.disk], tries: 3, or: "not mounted")
            for path in try FileManager.default.subpathsOfDirectory(atPath: mount.path) where path.hasPrefix("a.kext") {
                let attributes = try FileManager.default.attributesOfItem(atPath: mount.appending(path: path).path)
                owners.insert(try #require(attributes[.ownerAccountID] as? Int)); owners.insert(try #require(attributes[.groupOwnerAccountID] as? Int))
            }
        } catch {
            try? await attached.detach()
            throw error
        }
        try await attached.detach()
        #expect(owners == [0])
    }
}

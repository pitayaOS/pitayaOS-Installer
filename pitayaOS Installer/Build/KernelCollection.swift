import Foundation

/// Joins the kernel, our kexts and Apple's into the one file that macOS starts from. Works on copies: nothing of Apple's is changed, installed or loaded, and nobody has to be root.
/// The facts are from Documents/KernelCollection.md of BroadcomBCM2712.
nonisolated struct KernelCollection: Sendable {
    let kernel: URL
    /// Our own kexts.
    let kexts: [URL]
    /// The identifiers of Apple's kexts. What those need comes along.
    let appleKexts: [String]
    let kit: URL
    /// The kit's build, such as 25F71. The kit itself has to say the same.
    let build: String
    let output: URL
    let environment: [String: String]
    let log: URL
    /// For a drive that installs macOS. Then `appleKexts` has to name every kext that comes along, and no driver for USB drives and card readers may be among them: the installer must see no drive but its own, or it could take another one.
    var isForInstaller = false
    /// Of an installer with two collections. The one for every day may have drivers for other drives: no installer runs with it.
    var part: MacOSFile.KernelPart? = nil
    /// Apple's kexts that don't go together with ours. kmutil can bring one along because another needs it.
    var leftOut: Set<String> = []

    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The kernel collection couldn’t be made: \(what)" }
    }

    func make() async throws {
        let manager = FileManager.default, work = output.deletingLastPathComponent().appending(path: ".collection-\(UUID().uuidString)")
        let kit = try Kit(self.kit, build: build)
        try kit.checkOwner()
        let given = try kexts.map(Own.init).filter { $0.identifier != "io.xcr.RP1Test" }   // the build of the RP1 drivers makes this one, too, for their tests
        try Self.check(given, appleKexts: appleKexts, isForInstaller: isForInstaller, part: part)
        let names = Set(given.map(\.identifier)), hasDrive = names.contains(Self.pcie)
        let wanted = Set([Self.corecrypto] + appleKexts + names + (hasDrive ? [Self.pciFamily, Self.nvmeFamily] : [])).subtracting([Self.kernelName])   // the kernel itself: a list read from a collection names it, too
        let unknown = wanted.subtracting(names).filter { kit.kexts[$0] == nil }
        guard unknown.isEmpty else { throw Failure(what: "the Kernel Debug Kit doesn’t have \(Self.some(unknown)).") }

        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }
        let copies = work.appending(path: "kexts"), view = work.appending(path: "kit")
        for folder in [copies, view] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        for kext in given { try manager.copyItem(at: kext.folder, to: copies.appending(path: kext.folder.lastPathComponent)) }
        let changed = hasDrive ? ["IOPCIFamily.kext", "IONVMeFamily.kext"] : []
        for name in changed { try manager.copyItem(at: kit.extensions.appending(path: name), to: copies.appending(path: name)) }
        let size = try Self.letEverybodyRead(copies)
        if hasDrive {
            try Self.openPCIFamily(copies.appending(path: "IOPCIFamily.kext/Contents/MacOS/IOPCIFamily"))
            try Self.addLibrary("io.xcr.NVMeStubs", to: copies.appending(path: "IONVMeFamily.kext/Contents/Info.plist"))
        }
        for kext in given where kext.identifier == Self.nvme { try Self.sayThatTheDriveIsReady(copies.appending(path: "\(kext.folder.lastPathComponent)/Contents/Info.plist")) }
        // The kit without what is among the copies, or kmutil could take it from there
        let left = Set(changed + names.flatMap { kit.kexts[$0] ?? [] }.map(\.folder.lastPathComponent))
        for name in try manager.contentsOfDirectory(atPath: kit.extensions.path) where name.hasSuffix(".kext") && !left.contains(name) {
            try manager.createSymbolicLink(at: view.appending(path: name), withDestinationURL: kit.extensions.appending(path: name))
        }
        let copy = work.appending(path: "kernel")
        try Self.markedARM64e(Data(contentsOf: kernel)).write(to: copy)

        // kmutil takes only kexts that belong to root. On an image of our own we can say so
        let image = work.appending(path: "kexts.dmg")
        // This one and the attaching below go on to their end also if the build is cancelled: an hdiutil that is broken off can leave the image attached, and then nobody would detach it
        try await Task.detached { try await run(["/usr/bin/hdiutil", "create", "-quiet", "-size", "\(size * 5 / 4 / 1_048_576 + 20)m", "-fs", "HFS+", "-layout", "NONE", "-volname", "kexts", "-srcfolder", copies.path, "-format", "UDRW", image.path], or: "the image of the kexts wasn’t made.") }.value
        try Task.checkCancellation()
        var volume = try Data(contentsOf: image)
        try HFSVolume.giveToRoot(&volume)
        try volume.write(to: image)
        let made = work.appending(path: "made"), result = work.appending(path: "made.development")
        // The collection keeps the path of each of our kexts. This one says nothing about whose Mac it was
        let mount = URL(filePath: "/private/tmp/pitayaOS-\(UUID().uuidString.prefix(8))")
        try manager.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { rmdir(mount.path) }
        let tools = DiskTools(environment: environment, log: log), attached = try await Task.detached { try await AttachedImage.attach(image, readOnly: true, owners: true, tools: tools) }.value
        do {
            // Not AttachedImage.mounted: diskutil has to be told here, too, that the owners count
            try await tools.run(["/usr/sbin/diskutil", "mount", "readOnly", "nobrowse", "-mountOptions", "owners", "-mountPoint", mount.path, attached.disk], tries: 3, or: "The image of the kexts couldn’t be opened.")
            // It ends with an error also where it made a good one; what counts is what is in it
            try? await run(["/usr/bin/kmutil", "create", "-z", "-x", "-V", "development", "-a", "arm64e", "-n", "boot", "-s", "none", "--build", build,
                            "-r", view.path, "-r", mount.path, "-B", made.path, "-k", copy.path] + wanted.sorted().flatMap { ["-b", $0] }, or: "")
            try Task.checkCancellation()
        } catch {
            try? await attached.detach()
            throw error
        }
        try await attached.detach()
        guard manager.fileExists(atPath: result.path) else { throw Failure(what: "kmutil made none.") }
        try Self.check(Contents(of: result), wanted: wanted, own: given, kit: kit, kernel: copy, isForInstaller: isForInstaller, part: part, leftOut: leftOut)
        try Task.checkCancellation()
        try? manager.removeItem(at: output)
        try manager.moveItem(at: result, to: output)
    }

    /// The identifiers of the kexts in a collection.
    static func contents(of collection: URL) -> Set<String> { (try? Contents(of: collection)).map { Set($0.kexts.keys) } ?? [] }

    static func identifier(of kext: URL) throws -> String { try Own(kext).identifier }
}

// MARK: - What goes in

nonisolated extension KernelCollection {
    static let pcie = "io.xcr.BroadcomBCM2712PCIe", nvme = "io.xcr.BroadcomBCM2712NVMe", memoryDisk = "io.xcr.PitayaMemoryDisk", stubs = "io.xcr.NVMeStubs", card = "io.xcr.BroadcomBCM2712SDHCI"
    static let pciFamily = "com.apple.iokit.IOPCIFamily", nvmeFamily = "com.apple.iokit.IONVMeFamily", corecrypto = "com.apple.kec.corecrypto", kernelName = "com.apple.kernel"
    /// PitayaSecrets has the name of this kext of Apple's, because AppleVirtualPlatform links to it.
    static let secrets = "com.apple.iokit.AppleVirtIOStorage"

    /// One of our kexts.
    struct Own {
        let folder: URL, identifier: String, version: String, info: [String: Any]

        init(_ folder: URL) throws {
            guard let info = KernelCollection.properties(folder.appending(path: "Contents/Info.plist")), let identifier = info["CFBundleIdentifier"] as? String else { throw Failure(what: "\(folder.lastPathComponent) has no identifier.") }
            (self.folder, self.identifier, self.info, version) = (folder, identifier, info, info["CFBundleVersion"] as? String ?? "")
        }

        var programs: Set<UUID> { (info["CFBundleExecutable"] as? String).map { Program.uuids(of: folder.appending(path: "Contents/MacOS/\($0)")) } ?? [] }

        /// Whether this text is in its program.
        func holds(_ text: String) -> Bool { Self.holds(text, in: folder) }

        static func holds(_ text: String, in kext: URL) -> Bool {
            guard let name = KernelCollection.properties(kext.appending(path: "Contents/Info.plist"))?["CFBundleExecutable"] as? String, let program = try? Data(contentsOf: kext.appending(path: "Contents/MacOS/\(name)")) else { return false }
            return program.range(of: Data(text.utf8)) != nil
        }

        /// Whether it is a driver for this part of the device tree.
        func drives(_ part: String) -> Bool {
            (info["IOKitPersonalities"] as? [String: Any] ?? [:]).values.contains { entry in
                let match = (entry as? [String: Any])?["IONameMatch"]
                return match as? String == part || (match as? [String])?.contains(part) == true
            }
        }
    }

    /// Whether these kexts belong together. All of that would otherwise only be seen on the board.
    static func check(_ own: [Own], appleKexts: [String], isForInstaller: Bool, part: MacOSFile.KernelPart? = nil) throws {
        let names = Set(own.map(\.identifier))
        for name in names where own.count(where: { $0.identifier == name }) > 1 { throw Failure(what: "\(name) is there twice.") }
        for name in names where name.hasPrefix("io.xcr.RaspberryPiRP1") {
            let new = name.replacing("RaspberryPiRP1", with: "RP1", maxReplacements: 1)
            if names.contains(new) { throw Failure(what: "\(name) and \(new) are the same driver under its old and its new name.") }
        }
        // Apple's own driver would take the drive, and it doesn't know that the drive can't see the processor's caches: data would be damaged
        if names.contains(pcie), let missing = [nvme, stubs].first(where: { !names.contains($0) }) { throw Failure(what: "\(pcie) needs \(missing).") }
        // It alone would find no way to its memory, and films would silently stay with the processor. Older ones than these two leave the decoder of some boards alone
        if names.contains("io.xcr.BroadcomBCM2712HEVC") {
            for (name, oldest) in ["io.xcr.BroadcomBCM2712HEVC": 4, "io.xcr.BroadcomBCM2712IOMMU": 3, "io.xcr.BroadcomBCM2712Watchdog": 4] as KeyValuePairs {
                guard let driver = own.first(where: { $0.identifier == name }) else { throw Failure(what: "io.xcr.BroadcomBCM2712HEVC needs \(name).") }
                if let draft = draft(driver.version), draft < oldest { throw Failure(what: "films need \(name) 1.0.0d\(oldest) or newer, and this one is \(driver.version).") }
            }
            // The watchdog restarts a board whose decoder hangs. Without that the decoder does nothing, and says so only in the kernel's log
            guard own.contains(where: { $0.identifier == "io.xcr.BroadcomBCM2712Watchdog" && $0.holds("bcm2712-guard") }) else { throw Failure(what: "this io.xcr.BroadcomBCM2712Watchdog has no guard for the film decoder.") }
        }
        // It would not start without Apple's, and beside it these two would start as on a Mac that has such a chip
        if names.contains("io.xcr.PitayaSMC") {
            if !appleKexts.contains("com.apple.driver.AppleSMC") { throw Failure(what: "io.xcr.PitayaSMC needs com.apple.driver.AppleSMC.") }
            if let other = ["com.apple.driver.AppleSmartBatteryManager", "com.apple.private.KextAudit"].first(where: appleKexts.contains) { throw Failure(what: "\(other) can’t be used together with io.xcr.PitayaSMC.") }
        }
        // Without one the kernel stops after some ten minutes; two would fight for the same part
        let watchdogs = own.filter { $0.drives("brcm,bcm2712-pm") }.map(\.identifier).sorted()
        if watchdogs.count > 1 { throw Failure(what: "\(watchdogs.joined(separator: " and ")) are both drivers for the watchdog. Only one can be used.") }
        // The loader puts Recovery's disk into memory, and this one makes a disk of it
        let hasMemoryDisk = names.contains(memoryDisk)
        // Its job finds the package with the graphics files on FIRMWARE, which is a FAT volume, and so early macOS takes no driver from elsewhere
        if names.contains("io.xcr.PitayaSetup"), !appleKexts.contains("com.apple.filesystems.msdosfs") { throw Failure(what: "io.xcr.PitayaSetup needs com.apple.filesystems.msdosfs.") }
        // Else kmutil takes Apple's own kext of that name without a word, and no password works
        if appleKexts.contains("com.apple.driver.AppleVPKeyStore"), !names.contains(secrets) { throw Failure(what: "Apple’s store of keys needs PitayaSecrets.") }

        guard isForInstaller else { return }
        if watchdogs.isEmpty { throw Failure(what: "there is no driver for the watchdog.") }
        if part == .everyday { if hasMemoryDisk { throw Failure(what: "\(memoryDisk) is for Recovery only.") } } else if !hasMemoryDisk { throw Failure(what: "there is no driver for Recovery’s disk.") }
        if !names.contains(pcie) { throw Failure(what: "there is no driver for the drive.") }
        // Older ones understand the device tree's word for the slot in another way
        // An image is for boards with both kinds of chip, and says "all" for the cards. Before d15 the driver then wrote to the card that a C0 or C1 had started from, which nobody has tried, and d16 is the first public one
        if let driver = own.first(where: { $0.identifier == card }), let draft = draft(driver.version), draft < 16 { throw Failure(what: "\(card) is \(driver.version). It has to be 1.0.0d16 or newer.") }
        if !names.contains(secrets) { throw Failure(what: "PitayaSecrets is missing.") }
        if let driver = own.first(where: { $0.identifier == nvme }), let draft = draft(driver.version), draft < 12 { throw Failure(what: "macOS can’t be installed with \(nvme) \(driver.version). It has to be 1.0.0d12 or newer.") }
        for (name, reason) in neededToInstall where !appleKexts.contains(name) { throw Failure(what: "\(name) is missing. \(reason)") }
        // A card in the board's slot may have a loader or a Linux on it that the board starts from, and the installer would offer to erase it. So it is only for every day
        if let driver = ((part == .everyday ? [] : appleKexts) + names.filter { $0 != card || part != .everyday }).sorted().first(where: isForOtherDrives) { throw Failure(what: "\(driver) must not be in it: the installer could take another drive.") }
    }

    /// kmutil doesn't miss these, and the installation fails late without them.
    private static let neededToInstall: KeyValuePairs = [
        "com.apple.iokit.IOHIDEventDriver": "Without it keyboards and mice don’t work.",
        "com.apple.AppleEmbeddedSimpleSPINORFlasher": "The installer writes to the board’s settings chip through it.",
        "com.apple.driver.AppleMobileApNonce": "The installer asks it for a number.",
        "com.apple.driver.DiskImages": "The installer opens its disk images with it.",
        "com.apple.driver.AppleVPKeyStore": "Without it there are no accounts with a password.",
    ]

    /// IOCDStorageFamily stays: other kexts need it as a library, and it drives nothing alone.
    static func isForOtherDrives(_ identifier: String) -> Bool { ["SDHCI", "SCSI", "USBMassStorage", "CardReader", "USBODD"].contains { identifier.contains($0) } }

    /// 12 for 1.0.0d12, nil for a version of another kind.
    static func draft(_ version: String) -> Int? { version.wholeMatch(of: /1\.0\.0d([0-9]{1,6})/).flatMap { Int($0.1) } }

    static func properties(_ file: URL) -> [String: Any]? { (try? PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)) as? [String: Any] }

    private static func some(_ names: Set<String>) -> String { names.sorted().prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) others" : "") }

    /// Apple's Kernel Debug Kit: which kexts it has, and which programs are in them.
    struct Kit {
        struct Kext {
            /// The one that lies directly in the kit's folder of kexts. A plug-in lies somewhere inside of it.
            let folder: URL
            let version: String?
            /// The usual program and the one for development. kmutil prefers the latter.
            let programs: [URL]
            /// Stands for a part of the kernel, such as com.apple.kpi.bsd.
            let isKernel: Bool
        }

        let extensions: URL
        private(set) var kexts: [String: [Kext]] = [:]

        /// The folder's name may say something else than what is in it, so only its own file counts.
        init(_ kit: URL, build: String) throws {
            extensions = kit.appending(path: "System/Library/Extensions")
            guard let found = KernelCollection.properties(kit.appending(path: "System/Library/CoreServices/SystemVersion.plist"))?["ProductBuildVersion"] as? String else { throw Failure(what: "“\(kit.lastPathComponent)” isn’t a complete Kernel Debug Kit. Install Apple’s kit again.") }
            // kmutil would mix two kits without a word
            guard found == build else { throw Failure(what: "the Kernel Debug Kit is for macOS \(found), and this macOS is \(build). Install the kit for \(build).") }
            let folders = try FileManager.default.contentsOfDirectory(at: extensions, includingPropertiesForKeys: nil).filter { $0.pathExtension == "kext" }
            // An update of macOS once left a kit with 30 of its 729 kexts
            let names = Set(folders.map { $0.deletingPathExtension().lastPathComponent })
            if let missing = ["IOPCIFamily", "IONVMeFamily", "IOStorageFamily", "IONetworkingFamily", "IOUSBHostFamily", "IOSerialFamily", "corecrypto"].first(where: { !names.contains($0) }) {
                throw Failure(what: "the Kernel Debug Kit has only \(folders.count) kexts, and \(missing) isn’t among them. An update of macOS can do that. Install Apple’s kit again.")
            }
            for folder in folders { add(folder, of: folder) }
        }

        private mutating func add(_ kext: URL, of folder: URL) {
            // Most have a folder Contents; System and IOGraphicsFamily don't
            for (inner, programs) in [("Contents", "MacOS"), ("", "")] {
                let place = inner.isEmpty ? kext : kext.appending(path: inner)
                if let info = KernelCollection.properties(place.appending(path: "Info.plist")), let identifier = info["CFBundleIdentifier"] as? String {
                    let program = (info["CFBundleExecutable"] as? String).map { (programs.isEmpty ? place : place.appending(path: programs)).appending(path: $0) }
                    kexts[identifier, default: []].append(Kext(folder: folder, version: info["CFBundleVersion"] as? String, programs: program.map { [$0, URL(filePath: $0.path + "_development")] } ?? [],
                                                               isKernel: folder.lastPathComponent == "System.kext"))
                }
                let plugIns = (try? FileManager.default.contentsOfDirectory(at: place.appending(path: "PlugIns"), includingPropertiesForKeys: nil)) ?? []
                for plugIn in plugIns where plugIn.pathExtension == "kext" { add(plugIn, of: folder) }
            }
        }

        /// kmutil takes only kexts that belong to root.
        func checkOwner() throws {
            guard try FileManager.default.attributesOfItem(atPath: extensions.appending(path: "IOPCIFamily.kext").path)[.ownerAccountID] as? NSNumber == 0 else {
                throw Failure(what: "the Kernel Debug Kit doesn’t belong to the system, as after copying it. Install it with Apple’s own package.")
            }
        }

        func isKernel(_ identifier: String) -> Bool { identifier.hasPrefix("com.apple.kpi.") || kexts[identifier]?.contains(where: \.isKernel) == true }
    }
}

// MARK: - What came out

nonisolated extension KernelCollection {
    /// What a finished collection holds, read from the file itself.
    struct Contents {
        struct Kext {
            let info: [String: Any]
            /// Of its program. Some kexts are only a property list.
            let program: UUID?
            var version: String? { info["CFBundleVersion"] as? String }
            /// The kexts that this one needs.
            var libraries: Set<String> { Set(info.filter { $0.key.hasPrefix("OSBundleLibraries") }.values.flatMap { ($0 as? [String: Any] ?? [:]).keys }) }
        }

        let data: Data
        let kernel: UUID?
        private(set) var kexts: [String: Kext] = [:]
        /// The property lists of all kexts, as they stand in the file.
        let lists: Data

        init(of file: URL) throws { try self.init(Data(contentsOf: file, options: .mappedIfSafe)) }

        init(_ data: Data) throws {
            let damaged = Failure(what: "the file is damaged.")
            guard let commands = Program.commands(in: data), data.read(UInt32.self, at: 12) == 12 else { throw damaged }   // 12: a set of files
            /// A number of 64 bits that is a place in this file.
            func place(_ at: Int) throws -> Int {
                guard let place = Int(exactly: data.read(UInt64.self, at: at)), place <= data.count else { throw damaged }
                return place
            }
            var programs: [String: UUID] = [:], found: Data?
            for command in commands {
                if command.kind == 0x8000_0035 {   // LC_FILESET_ENTRY: one program
                    guard command.size >= 32 else { throw damaged }
                    let name = Int(data.read(UInt32.self, at: command.at + 24)), start = try place(command.at + 16)
                    guard name >= 32, name < command.size, let program = Program.uuid(in: data, at: start) else { throw damaged }
                    programs[String(decoding: data.dropFirst(command.at + name).prefix(command.size - name).prefix { $0 != 0 }, as: UTF8.self)] = program
                } else if command.kind == 0x19 {   // LC_SEGMENT_64
                    guard command.size >= 72 else { throw damaged }
                    guard data.dropFirst(command.at + 8).prefix(16).prefix(while: { $0 != 0 }).elementsEqual("__PRELINK_INFO".utf8) else { continue }
                    let start = try place(command.at + 40), size = try place(command.at + 48)
                    guard size <= data.count - start else { throw damaged }
                    found = data.dropFirst(start).prefix(size).prefix { $0 != 0 }
                }
            }
            guard let found, let all = (try? PropertyListSerialization.propertyList(from: found, format: nil)) as? [String: Any], let infos = all["_PrelinkInfoDictionary"] as? [[String: Any]] else { throw damaged }
            (self.data, lists, kernel) = (data, found, programs.removeValue(forKey: KernelCollection.kernelName))
            for info in infos {
                guard let identifier = info["CFBundleIdentifier"] as? String else { throw damaged }
                kexts[identifier] = Kext(info: info, program: programs.removeValue(forKey: identifier))
            }
            guard programs.isEmpty else { throw damaged }
        }

        /// What is inside although it was not asked for, and nothing that was asked for needs it.
        func notNeeded(by wanted: Set<String>) -> Set<String> {
            var reached = Set<String>(), open = Array(wanted)
            while let next = open.popLast() { if reached.insert(next).inserted { open += kexts[next]?.libraries.subtracting(reached) ?? [] } }
            return Set(kexts.keys).subtracting(reached)
        }

        /// Whether the kernel looks by itself where the system libraries lie. Then dyld_flags must stand in no line, as a word there wins.
        var findsTheLibraries: Bool { holds("launchd: the shared cache is %s") }

        /// Whether it also sees that the installer's second stage has none to wait for.
        var startsTheInstaller: Bool { holds("not there, and no cryptex can be") }

        /// Whether this kernel starts a macOS that Apple's installer has set up. There Apple's small system comes first, and then the libraries of macOS have to be put in out of a disk image.
        /// Some versions of ours leave that out, and some keep a part of the device tree from macOS that it waits for: the installation goes through, and then macOS never starts. The first that can do both by itself says it with this text. The one before all of them has neither fault.
        var startsAnInstalledMacOS: Bool {
            findsTheLibraries || !["('chosen', 'defaults', 'options')", "trust caches: accepted from the boot loader"].contains(where: holds)
        }

        /// Whether the kernel or a kext asks for this start argument: the word stands there alone. As a part of longer names it means nothing.
        func asksFor(_ argument: String) -> Bool { holds("\0\(argument)\0") }

        func holds(_ text: String) -> Bool {
            let text = Array(text.utf8)
            return data.withUnsafeBytes { memmem($0.baseAddress, $0.count, text, text.count) != nil }
        }
    }

    /// Whether the collection is what was asked for. kmutil may leave something out or take it from elsewhere without a word, so its own answer isn't enough.
    static func check(_ made: Contents, wanted: Set<String>, own: [Own], kit: Kit, kernel: URL, isForInstaller: Bool, part: MacOSFile.KernelPart? = nil, leftOut: Set<String> = []) throws {
        if let name = leftOut.sorted().first(where: { made.kexts[$0] != nil }) { throw Failure(what: "\(name) came along, and it doesn’t go together with one of our drivers.") }
        let missing = wanted.filter { made.kexts[$0] == nil }
        guard missing.isEmpty else { throw Failure(what: "\(missing.count) of \(wanted.count) kexts are not in it: \(some(missing)).") }
        guard let program = made.kernel, Program.uuids(of: kernel).contains(program) else { throw Failure(what: "another kernel is in it.") }
        if isForInstaller, !made.startsAnInstalledMacOS { throw Failure(what: "this version of the kernel can’t start a macOS that Apple’s installer has set up. Choose another version of xnu.") }
        // For an installer the list is complete: what comes along unnamed was not tried with it
        let surplus = (isForInstaller ? Set(made.kexts.keys).subtracting(wanted) : made.notNeeded(by: wanted)).filter { !kit.isKernel($0) }
        guard surplus.isEmpty else { throw Failure(what: "something is in it that wasn’t asked for: \(some(surplus)).") }
        if isForInstaller, part != .everyday, let driver = made.kexts.keys.sorted().first(where: isForOtherDrives) { throw Failure(what: "\(driver) must not be in it: the installer could take another drive.") }

        for kext in own {
            guard let inside = made.kexts[kext.identifier], inside.version == kext.version, let program = inside.program, kext.programs.contains(program) else { throw Failure(what: "\(kext.identifier) in it isn’t the one that was given.") }
        }
        let ours = Set(own.map(\.identifier))
        let foreign = Set(made.kexts.filter { identifier, kext in
            guard !ours.contains(identifier), !kit.isKernel(identifier) else { return false }
            return kit.kexts[identifier]?.contains { known in
                let programs = known.programs.reduce(into: Set<UUID>()) { $0.formUnion(Program.uuids(of: $1)) }
                return known.version == kext.version && (kext.program.map(programs.contains) ?? programs.isEmpty)
            } != true
        }.keys)
        guard foreign.isEmpty else { throw Failure(what: "\(foreign.count) of Apple’s kexts in it are not those of the Kernel Debug Kit: \(some(foreign)).") }

        if ours.contains(secrets), !made.holds("PitayaSecretsRecords") { throw Failure(what: "\(secrets) in it isn’t PitayaSecrets.") }
        if let driver = made.kexts[nvme], needsNANDStatus(driver.version ?? "") {
            guard let entry = (driver.info["IOKitPersonalities"] as? [String: [String: Any]])?.values.first(where: isTheDrive), entry["AppleNANDStatus"] as? String == "Ready", entry["IOPrimaryDriverTerminateOptions"] == nil else {
                throw Failure(what: "\(nvme) in it doesn’t say that the drive is ready.")
            }
        }
        if isForInstaller, made.lists.range(of: Data("/Users/".utf8)) != nil { throw Failure(what: "the path of a home folder is in it.") }
    }

    /// What a Mach-O file says about itself.
    enum Program {
        /// The load commands of the file that begins at this place, or nil if it isn't one for arm64 or is damaged.
        static func commands(in data: Data, at start: Int = 0) -> [(kind: UInt32, at: Int, size: Int)]? {
            guard start >= 0, start <= data.count, data.count - start >= 32, data.read(UInt32.self, at: start) == 0xFEED_FACF, data.read(UInt32.self, at: start + 4) == 0x0100_000C else { return nil }
            let count = Int(data.read(UInt32.self, at: start + 16)), size = Int(data.read(UInt32.self, at: start + 20)), end = start + 32 + size
            guard end <= data.count, count <= size / 8 else { return nil }
            var commands: [(kind: UInt32, at: Int, size: Int)] = [], at = start + 32
            for _ in 0..<count {
                guard end - at >= 8 else { return nil }
                let size = Int(data.read(UInt32.self, at: at + 4))
                guard size >= 8, size <= end - at else { return nil }
                commands.append((data.read(UInt32.self, at: at), at, size))
                at += size
            }
            return commands
        }

        static func uuid(in data: Data, at start: Int = 0) -> UUID? {
            guard let command = commands(in: data, at: start)?.first(where: { $0.kind == 0x1B && $0.size >= 24 }) else { return nil }
            return UUID(uuid: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: command.at + 8, as: uuid_t.self) })
        }

        /// Of a file for one kind of processor or for several. Only the parts for arm64 count.
        static func uuids(of file: URL) -> Set<UUID> { (try? Data(contentsOf: file, options: .mappedIfSafe)).map(uuids) ?? [] }

        static func uuids(in data: Data) -> Set<UUID> {
            guard data.count >= 8 else { return [] }
            let magic = UInt32(bigEndian: data.read(UInt32.self, at: 0)), isWide = magic == 0xCAFE_BABF
            guard isWide || magic == 0xCAFE_BABE else { return Set([uuid(in: data)].compactMap { $0 }) }
            let count = Int(UInt32(bigEndian: data.read(UInt32.self, at: 4))), size = isWide ? 32 : 20
            guard count <= (data.count - 8) / size else { return [] }
            return Set((0..<count).compactMap { index in
                let at = 8 + index * size
                return Int(exactly: isWide ? UInt64(bigEndian: data.read(UInt64.self, at: at + 8)) : UInt64(UInt32(bigEndian: data.read(UInt32.self, at: at + 8)))).flatMap { uuid(in: data, at: $0) }
            })
        }
    }
}

// MARK: - Changes in the copies

nonisolated extension KernelCollection {
    /// kmutil runs as the user, and in the image all belongs to root: what only its owner may read, kmutil couldn't. Gives back how many bytes there are.
    static func letEverybodyRead(_ folder: URL) throws -> Int {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func open(_ url: URL) throws -> Int {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { return 0 }
            let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
            let isFolder = values.isDirectory == true
            try FileManager.default.setAttributes([.posixPermissions: mode & 0o777 | (isFolder || mode & 0o111 != 0 ? 0o755 : 0o644)], ofItemAtPath: url.path)
            guard isFolder else { return values.fileSize ?? 0 }
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).reduce(0) { try $0 + open($1) }
        }
        return try open(folder)
    }

    /// Up to d11 the driver can't install macOS at all, and from d15 on it says so itself.
    static func needsNANDStatus(_ version: String) -> Bool { draft(version).map { (12...14).contains($0) } ?? false }

    private static func isTheDrive(_ personality: [String: Any]) -> Bool { personality["IOClass"] as? String == "BroadcomBCM2712NVMe" }

    /// The second stage of Apple's installer waits for a drive that says this, for ever if need be. And d12 lets macOS put another driver in place later, which hides the partitions from the installer until then.
    static func sayThatTheDriveIsReady(_ plist: URL) throws {
        guard var info = properties(plist), let version = info["CFBundleVersion"] as? String else { throw Failure(what: "\(nvme) isn’t as expected.") }
        guard needsNANDStatus(version) else { return }
        guard var personalities = info["IOKitPersonalities"] as? [String: [String: Any]], let name = personalities.first(where: { isTheDrive($0.value) })?.key else { throw Failure(what: "\(nvme) isn’t as expected.") }
        personalities[name]?["AppleNANDStatus"] = "Ready"
        personalities[name]?["IOPrimaryDriverTerminateOptions"] = nil
        info["IOKitPersonalities"] = personalities
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
    }

    /// kmutil puts Apple's arm64e kexts only beside an arm64e kernel, and the board's says that it is arm64.
    static func markedARM64e(_ kernel: Data) throws -> Data {
        var kernel = Data(kernel)
        guard kernel.count > 32, kernel.read(UInt32.self, at: 0) == 0xFEED_FACF, kernel.read(UInt32.self, at: 4) == 0x0100_000C else { throw Failure(what: "the kernel isn’t one for arm64.") }
        kernel.write(UInt32(0xC000_0002), at: 8)
        return kernel
    }

    /// IOPCIFamily has the class that our PCI Express driver is built on, but a list in it says that others may not link to it. With another name nobody heeds that list.
    static func openPCIFamily(_ binary: URL) throws {
        func section(_ name: String) -> Data { Data(name.utf8) + Data(count: 16 - name.utf8.count) + Data("__LINKINFO".utf8) + Data(count: 6) }
        var data = try Data(contentsOf: binary), found = false
        while let range = data.range(of: section("__symbolsets")) {
            data.replaceSubrange(range, with: section("__notheeded"))
            found = true
        }
        guard found else { throw Failure(what: "IOPCIFamily of this Kernel Debug Kit isn’t as expected.") }
        try data.write(to: binary)
    }

    private static func addLibrary(_ identifier: String, to plist: URL) throws {
        guard var info = properties(plist), var libraries = info["OSBundleLibraries"] as? [String: Any] else {
            throw Failure(what: "IONVMeFamily of this Kernel Debug Kit isn’t as expected.")
        }
        libraries[identifier] = "1.0.0"
        info["OSBundleLibraries"] = libraries
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
    }

    private func run(_ arguments: [String], or message: String) async throws {
        do { try await Command(arguments: arguments, folder: output.deletingLastPathComponent(), environment: environment, log: log).run() } catch is Command.Failure { throw Failure(what: message) }
    }
}

/// An HFS+ volume in a raw image. Names and places as in Apple's Technical Note TN1150; its numbers are big-endian.
nonisolated enum HFSVolume {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// Every file and folder belongs to root:wheel afterwards. With `restricted` each has the flag of macOS's protected folders as well, which nobody may set on a Mac.
    static func giveToRoot(_ image: inout Data, restricted: Bool = false) throws {
        func number<T: FixedWidthInteger>(_: T.Type, _ at: Int) throws -> Int {
            guard at >= 0, at + MemoryLayout<T>.size <= image.count else { throw Failure(errorDescription: "The image of the kexts is damaged.") }
            return Int(T(bigEndian: image.read(T.self, at: at)))
        }
        let header = 1024
        guard try [0x482B, 0x4858].contains(number(UInt16.self, header)) else { throw Failure(errorDescription: "The image of the kexts isn’t an HFS+ volume.") }
        let block = try number(UInt32.self, header + 40)
        let pieces = try (0..<8).map { try (first: number(UInt32.self, header + 288 + 8 * $0), count: number(UInt32.self, header + 292 + 8 * $0)) }.filter { $0.count > 0 }
        // A new image's catalog is always in one piece
        guard pieces.count == 1, let catalog = pieces.first else { throw Failure(errorDescription: "The image’s catalog is in more than one piece.") }
        guard block <= 1 << 20 else { throw Failure(errorDescription: "The image of the kexts is damaged.") }
        let start = catalog.first * block, end = start + catalog.count * block, node = try number(UInt16.self, start + 32)
        guard node >= 512, end <= image.count else { throw Failure(errorDescription: "The image of the kexts is damaged.") }
        var changed = 0
        for at in stride(from: start, to: end, by: node) where try number(UInt8.self, at + 8) == 0xFF {   // a leaf
            for index in 0..<(try number(UInt16.self, at + 10)) {
                let record = try at + number(UInt16.self, at + node - 2 * (index + 1))
                var data = try record + 2 + number(UInt16.self, record)
                data += (data - at) & 1
                guard try [1, 2].contains(number(UInt16.self, data)) else { continue }   // a folder or a file
                guard data + 40 <= image.count else { throw Failure(errorDescription: "The image of the kexts is damaged.") }
                image.write(UInt64(0), at: data + 32)
                // The upper half of st_flags, as Apple's kernel writes it there: SF_RESTRICTED
                if restricted { image.write(UInt8(0x08), at: data + 40) }
                changed += 1
            }
        }
        guard changed > 0 else { throw Failure(errorDescription: "Nothing was found in the image of the kexts.") }
    }
}

nonisolated extension Data {
    /// A number at this place, as it lies there. The place counts from the beginning also in a part of other data.
    func read<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
    }

    mutating func write<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: offset, as: T.self) }
    }
}

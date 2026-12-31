import CryptoKit
import Foundation

/// Makes the image of a drive out of the parts that are built: Recovery, Apple's package, our kernel and drivers, and what comes onto the new macOS.
nonisolated struct InstallerBuild: Sendable {
    let plan: BuildPlan
    let settings: ImageSettings
    let work: WorkFolder
    let environment: [String: String]

    struct Failure: LocalizedError { let errorDescription: String? }

    /// The steps, for the bar and the time that is left.
    static let stages = ["Recovery", "Setup files", "Start file", "Drive image"]
    /// Among the built parts. The second one is only there if Recovery has one of its own.
    static let collection = "KernelCollection", recoveryCollection = "RecoveryCollection"
    /// Behind them if the image goes to a drive at once.
    static let writingText = "Writing to the drive", verifyingText = "Verifying the image on the drive"

    /// `report`: the stage, and how much of it is done.
    @concurrent func make(report: @Sendable @escaping (String, Double) -> Void) async throws -> DriveImage {
        guard let macOS = plan.components[.macOS], let build = macOS.build, let size = settings.bytes else { throw Failure(errorDescription: "The version of macOS or the size of the drive isn’t known.") }
        let log = work.log(of: "Installer")
        try Data().write(to: log)
        let tools = DiskTools(log: log), folder = work.root.appending(path: "Installer"), manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An "Install macOS" app has Apple's package in it, under another name
        let package = macOS.url.appending(path: "Contents/SharedSupport/\(InstallSource.packageName)")
        let metalBundle = try part("BroadcomV3D71MTLDriver.bundle")
        var record = PartsRecord(release: plan.release, macOS: "\(macOS.version ?? "") (\(build))", driveBytes: size, projects: plan.projects)

        record.readyPrograms = SetupPackage.readyPrograms(in: metalBundle)

        // Apple's own Recovery is the same each time, so it is kept, with its checksum
        report(Self.stages[0], 0)
        let apple = folder.appending(path: "Recovery-\(build).img"), new = folder.appending(path: "Recovery-new.img"), recovery = folder.appending(path: "Recovery.img")
        let sum = apple.appendingPathExtension("sha256")
        for file in [new, recovery] { try? manager.removeItem(at: file) }
        if try !manager.fileExists(atPath: apple.path) || (try? String(contentsOf: sum, encoding: .utf8)) != Self.sum(of: apple) {
            for file in [apple, sum] { try? manager.removeItem(at: file) }
            try await InstallerPackage(url: package, build: build).makeRecovery(at: new, tools: tools)
            try Self.sum(of: new).write(to: sum, atomically: true, encoding: .utf8)
            try manager.moveItem(at: new, to: apple)
        }
        let restoreVersion = try await InstallerPackage(url: package, build: build).restoreVersion(tools: tools)
        try await RecoveryDisk(appleDisk: apple, metalBundle: metalBundle).make(at: recovery, tools: tools)
        defer { try? manager.removeItem(at: recovery) }
        try record.add(recovery, as: "Recovery")

        report(Self.stages[1], 0)
        let hasFilms = has("BroadcomBCM2712HEVC.kext")
        // The setup package has a fixed form. Whatever else a list wants to have on the drive would be left out without a word
        if let other = plan.files.first { throw Failure(errorDescription: "An installer can’t put “\(other.name)” to \(other.place.to).") }
        guard let names = StageTrees.parts(among: plan.projects.flatMap(\.parts)) else { throw Failure(errorDescription: "The lists don’t name one device tree for each start of \(plan.board.name).") }
        let trees = try names.mapValues { try DeviceTree(Data(contentsOf: part($0))) }
        guard let model = trees[.macOS]?.model else { throw Failure(errorDescription: "macOS’s device tree has no name for the machine.") }
        let installation = Installation(plan: plan, version: macOS.version ?? macOS.macOSVersion ?? "", build: build, longVersion: InstallerPackage.longVersion(restoreVersion) ?? "", model: model, set: SetupPackage.jobNumber)
        let shaderHelper = plan.projects.contains { $0.parts.contains(ShaderHelper.programName) } ? ShaderHelper(program: try part(ShaderHelper.programName), launchdFile: try part(ShaderHelper.launchdName)) : nil
        let setup = try await SetupPackage(metalBundle: metalBundle, settingsApp: part("Pi Settings.app"), model: model,
                                           filmHelper: hasFilms ? FilmHelper(program: part(FilmHelper.programName), launchdFile: part(FilmHelper.launchdName)) : nil, shaderHelper: shaderHelper, commands: has("install") ? .init(folder: part("install"), sums: part("install.sha256")) : nil, firstSettings: plan.firstSettings, installation: installation,
                                           installScript: part("install.sh"), format: part("FORMAT"), name: "pitayaOS \(plan.release)", work: folder, log: log).make()
        record.add(setup, as: "package.tgz")

        report(Self.stages[2], 0)
        // Everybody has Apple's compiler, as Xcode is needed anyway, and whoever has the same Xcode gets the same loader: one that was tried on a board
        let source = work.source(of: "planckBoot"), builder = LoaderBuilder(source: source, compiler: .apple, work: folder.appending(path: "Loader"), environment: environment, log: log), loader = try await builder.build()
        record.loaderCompiler = await builder.compilerVersion()
        record.add(loader.binary, as: "planckBoot"); record.add(loader.head, as: "planckBoot’s head")
        let collection = try Data(contentsOf: part(Self.collection), options: .alwaysMapped)
        record.add(collection, as: "Kernel collection")
        // Only what is in the collection may be asked for
        let joined = try KernelCollection.Contents(of: part(Self.collection)), kexts = joined.kexts, ofRecovery = try has(Self.recoveryCollection) ? KernelCollection.Contents(of: part(Self.recoveryCollection)) : nil
        if let ofRecovery {
            record.add(ofRecovery.data, as: "Recovery’s kernel collection")
            guard ofRecovery.kexts["io.xcr.BroadcomV3D71"] != nil, ofRecovery.kernel == joined.kernel else { throw Failure(errorDescription: "Recovery’s kernel collection hasn’t the drivers that this image needs.") }
        }
        // macOS can erase every card, also one that starts the board. Nobody gets that without having asked for it
        guard kexts[KernelCollection.card] == nil || plan.options["card"]?.word == "on" else { throw Failure(errorDescription: "The kernel collection has the driver for SD cards, and nobody asked for it.") }
        guard kexts["io.xcr.PitayaSetup"] != nil, kexts["io.xcr.BroadcomV3D71"] != nil, (kexts["io.xcr.BroadcomBCM2712HEVC"] != nil) == hasFilms else { throw Failure(errorDescription: "The kernel collection hasn’t the drivers that this image needs.") }
        // With macOS's check of programs switched on, the graphics files have to be on a list: every program loads them. The others run by their own signature. An older loader would leave it out without a word, and the graphics would be missing
        var ownPrograms: Data?
        if !plan.bootArguments(for: .macOS).contains("amfi_get_out_of_my_way=1") {
            guard loader.binary.range(of: Data("our list".utf8)) != nil else { throw Failure(errorDescription: "This version of planckBoot takes no list of trusted programs, and without one macOS would refuse the graphics files.") }
            // A program that was changed after it was signed would still run as long as the protected folders are open. The loader closes them, when PitayaSetup's job says that it is done
            guard loader.binary.range(of: Data("protected folders are closed".utf8)) != nil, KernelCollection.Own.holds(StageTrees.setupName, in: try part("PitayaSetup.kext")) else {
                throw Failure(errorDescription: "This version of planckBoot or PitayaSetup can’t protect the folders of macOS, and without that its check of programs is worth little.")
            }
            // One writes the word into macOS's settings, the other one looks for it: under a name for the whole board, as in the first versions, or for each macOS. Else the folders would stay open for ever, and nobody would notice
            guard Self.agree(loader: loader.binary, setup: try Data(contentsOf: part("PitayaSetup.kext").appending(path: "Contents/MacOS/PitayaSetup"))) else {
                throw Failure(errorDescription: "These versions of planckBoot and PitayaSetup don’t belong together: macOS’s protected folders would never be closed. Choose the newest of both under “Versions…”.")
            }
            // Beside the graphics files only the program that loads them as root, before anybody has logged in
            ownPrograms = try TrustedList.make(of: [metalBundle] + (shaderHelper.map { [$0.program] } ?? []))
            // The bundle's two programs, for two kinds of processor each. Another one must not get onto the list unseen
            let others = try shaderHelper.map { try TrustedList.fingerprints(of: $0.program).count } ?? 0
            guard others <= 2, ownPrograms?.count == 24 + (4 + others) * 24 else { throw Failure(errorDescription: "The graphics files have other programs in them than this version of the app knows.") }
        }
        // Without its driver macOS would find neither a chip nor the partition
        guard plan.settingsPlace == .chip || kexts["io.xcr.PitayaNOR"] != nil else { throw Failure(errorDescription: "The kernel collection has no driver for settings in a partition.") }
        let arguments = StageArguments(plan.bootArguments)
        if let problem = [joined, ofRecovery].compactMap(\.self).lazy.compactMap({ arguments.problem(kernel: $0.asksFor, findsTheLibraries: $0.findsTheLibraries, startsTheInstaller: $0.startsTheInstaller) }).first { throw Failure(errorDescription: "The start arguments don’t fit the kernel: \(problem)") }
        try StageTrees.checkPictureMemory(in: trees, loader: loader.binary)
        try StageTrees.checkStore(in: trees, isNeeded: plan.settingsPlace == .partition)
        let image = StartImage(collection: collection, recoveryCollection: ofRecovery?.data, loader: loader, trees: trees,
                               arguments: arguments, build: build, bothUSBControllers: plan.options["usb"]?.word != "off", ownPrograms: ownPrograms, hasCardSlot: kexts[KernelCollection.card] != nil, macOSVersion: InstallerPackage.longVersion(restoreVersion))
        let start = try image.contents(), contents = try StartImage.check(start)
        guard contents.loader.head == loader.head, contents.ownPrograms == ownPrograms, contents.loader.binary.starts(with: loader.binary), 
              contents.kexts.allSatisfy({ $1 == ($0 == "com.apple.kernel" ? joined.kernel : kexts[$0]?.program) }) else { throw Failure(errorDescription: "The start file isn’t made of the parts that were built.") }
        record.add(start, as: "macos.img")
        var said = [contents]
        let second = try image.recoveryContents()
        if let second, let ofRecovery {
            let contents = try StartImage.checkRecovery(second)
            guard contents.build == build, contents.kexts.allSatisfy({ $1 == ($0 == "com.apple.kernel" ? ofRecovery.kernel : ofRecovery.kexts[$0]?.program) }) else { throw Failure(errorDescription: "Recovery’s start file isn’t made of the parts that were built.") }
            record.add(second, as: "recovery.img")
            said.append(contents)
        }
        record.arguments = Dictionary(uniqueKeysWithValues: said.flatMap { contents in contents.part.stages.map { ("\($0)", contents.arguments.line(for: $0)) } })
        guard record.arguments.count == StartStage.allCases.count else { throw Failure(errorDescription: "The start files aren’t for all starts.") }

        report(Self.stages[3], 0)
        guard let firmware = plan.boardFirmware else { throw Failure(errorDescription: "The lists don’t name the files that the board’s firmware needs.") }
        var files = try await BoardFirmwareFiles(firmware: firmware, folder: work.root.appending(path: "Firmware")).get()
        // Without them the board tells our loader nothing about itself, and it stops
        guard ["bcm2712-rpi-5-b.dtb", "overlays/overlay_map.dtb", "overlays/bcm2712d0.dtbo", "overlays/vc4-kms-v3d-pi5.dtbo", "overlays/nospi10.dtbo"].allSatisfy({ files[$0]?.isEmpty == false }) else {
            throw Failure(errorDescription: "The lists don’t name all the files that the board’s firmware needs.")
        }
        // The loader reads those of the radio chip at every start
        let radio = try radioFiles()
        files.merge(radio) { $1 }
        for (name, contents) in radio.sorted(by: { $0.key < $1.key }) { record.add(contents, as: name) }
        // For macOS's kernel and for the loader, or for neither: one alone does nothing
        let page = try await PasswordPage.isKnown(to: collection) && PasswordPage.isRead(by: loader.binary) ? PasswordPage(bundle: metalBundle, work: folder, tools: tools).make() : nil
        if let page { record.add(page, as: PasswordPage.fileName) }
        let parts = InstallerParts(build: build, startImage: start, recoveryImage: second, recoveryDisk: recovery, installerPackage: package, restoreVersion: restoreVersion, firmwareFiles: files, setupPackage: setup, wifiFile: plan.firstSettings.wifiFile, passwordPage: page, settings: plan.settingsPlace)
        let output = try free(name(size))
        let made = try await DriveImage.make(parts, size: size, at: output, tools: tools) { report(Self.stages[3], $1) }
        try Data(made.manifest.text.utf8).write(to: output.deletingPathExtension().appendingPathExtension("manifest"))
        try record.data.write(to: output.deletingPathExtension().appendingPathExtension("json"))
        return made
    }

    /// Whether both use the same name for the word that PitayaSetup's job is done.
    static func agree(loader: Data, setup: Data) -> Bool {
        let perSystem = Data("\(StageTrees.setupName)-".utf8)
        return (loader.range(of: perSystem) != nil) == (setup.range(of: perSystem) != nil)
    }

    /// What the chosen components want from the user's folder, for the root folder of FIRMWARE.
    private func radioFiles() throws -> [String: Data] {
        let names = plan.board.components(with: plan.options).flatMap { $0.firmware?.files ?? [] }
        guard !names.isEmpty else { return [:] }
        guard let folder = plan.components[.radioFirmware]?.url else { throw Failure(errorDescription: "The folder with the radio firmware isn’t chosen.") }
        return try Dictionary(uniqueKeysWithValues: names.map { name in
            // In Raspberry Pi OS some are links
            let data = try? Data(contentsOf: folder.appending(path: name).resolvingSymlinksInPath())
            // The most that the loader takes for the largest of them
            guard Distribution.isInside(name), !name.contains("/"), let data, !data.isEmpty, data.count <= 4 << 20 else { throw Failure(errorDescription: "The radio firmware’s file “\(name)” can’t be read, or it isn’t one.") }
            return (name, data)
        })
    }

    private func name(_ size: Int64) -> String { "pitayaOS \(plan.release) for \(plan.board.name), \((size / 1_000_000_000).formatted(.number.grouping(.never))) GB" }

    /// A file of the user's is never replaced: the next one gets a number.
    private func free(_ name: String) throws -> URL {
        for number in 1...999 {
            let names = ["img", "manifest", "json"].map { settings.folder.appending(path: "\(name)\(number == 1 ? "" : " \(number)").\($0)") }
            if !names.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return names[0] }
        }
        throw Failure(errorDescription: "There are too many images in “\(settings.folder.lastPathComponent)”.")
    }

    private static func sum(of file: URL) throws -> String { try SHA256.hash(data: Data(contentsOf: file, options: .alwaysMapped)).map { String(format: "%02x", $0) }.joined() }

    private func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: work.parts.appending(path: name).path) }

    private func part(_ name: String) throws -> URL {
        guard has(name) else { throw Failure(errorDescription: "“\(name)” is missing among the built parts.") }
        return work.parts.appending(path: name)
    }
}

/// What an image was made of. Builds of the same sources differ from Mac to Mac, so an image can only be checked against its own list.
nonisolated struct PartsRecord: Encodable, Sendable {
    struct Source: Encodable, Sendable { let name, from: String; let patches: [String] }
    struct Part: Encodable, Sendable { let name: String; let bytes: Int; let sha256: String }

    let release, macOS: String
    let driveBytes: Int64
    let sources: [Source]
    var parts: [Part] = []
    var arguments: [String: String] = [:]
    /// Of the graphics files. 0: every shader is compiled on the board.
    var readyPrograms = 0
    /// planckBoot's.
    var loaderCompiler = ""

    init(release: String, macOS: String, driveBytes: Int64, projects: [BuildPlan.Project]) {
        (self.release, self.macOS, self.driveBytes) = (release, macOS, driveBytes)
        // Without paths: the list may be shown to others
        sources = projects.map { item in
            let from = switch item.source {
            case .release: "\(item.project.url ?? "") \(item.project.commit ?? "")"
            case .version(let version): "\(item.project.url ?? "") \(version)"
            case .folder: "a folder on this Mac"
            case .built: "built parts on this Mac"
            }
            return Source(name: item.project.name, from: from, patches: item.source == .release ? (item.project.patches ?? []).map(\.file) : [])
        }
    }

    mutating func add(_ data: Data, as name: String) { parts.append(Part(name: name, bytes: data.count, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())) }
    mutating func add(_ file: URL, as name: String) throws { add(try Data(contentsOf: file, options: .alwaysMapped), as: name) }

    var data: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }
}

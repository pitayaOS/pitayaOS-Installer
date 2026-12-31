import Foundation
import Synchronization

/// Fetches and builds the projects of the release, joins the kernel collection, and makes the image of a drive if the lists have all that belongs to one. If the user has chosen a drive, the image is written to it, and nothing else ever writes there.
nonisolated struct ProjectBuildEngine: BuildEngine {
    struct Failure: LocalizedError { let errorDescription: String? }

    var work = WorkFolder.standard
    private let skip = SkipFlag()

    init(work: WorkFolder = .standard) { self.work = work }

    func skipVerification() { skip.value = true }
    var isSimulated: Bool { false }
    /// Only lists with a boot loader describe a whole installer.
    func makesInstaller(for plan: BuildPlan) -> Bool { plan.isForInstaller }

    func build(_ plan: BuildPlan) -> AsyncThrowingStream<BuildProgress, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached {
                do {
                    try await run(plan) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ plan: BuildPlan, report: @escaping @Sendable (BuildProgress) -> Void) async throws {
        skip.value = false
        try work.create()
        guard makesInstaller(for: plan), case .drive(let drive) = plan.destination else { return try await build(plan, on: nil, reporter(plan, report)) }
        // macOS asks for the password meanwhile: the clock starts behind that
        report(BuildProgress(stage: "Reserving the \(drive.nameInText)", fraction: 0))
        let hold = try await DriveHold.take(drive, tools: DiskTools(log: work.log(of: "Drives"))), reporter = reporter(plan, report)
        do {
            try await build(plan, on: hold, reporter)
        } catch {
            await hold.release(reporter.hasTouchedDrive ? .incomplete : .untouched)
            throw error
        }
        await hold.release(.finished)
    }

    private static let collection = "kernel collection"

    /// A file that two of the plan's parts would be. All of them come into one folder, by their names.
    static func madeTwice(_ projects: [BuildPlan.Project]) -> (file: String, projects: [String])? {
        var makers: [String: [String]] = [:]
        for item in projects { for part in item.parts { if let path = item.project.products?[part] { makers[(path as NSString).lastPathComponent, default: []].append(item.project.name) } } }
        return makers.filter { $0.value.count > 1 }.min { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private static func reader(_ drive: Drive) -> PiVerifier? { drive.nameInBoard.flatMap(PiVerifier.init(device:)) }
    private static func verifying(_ drive: Drive) -> String { reader(drive) == nil ? BuildTimes.verifying(inBoard: drive.isInBoard) : BuildTimes.verifyingInBoard }

    /// Knows all stages of this plan, in their order.
    private func reporter(_ plan: BuildPlan, _ send: @escaping @Sendable (BuildProgress) -> Void) -> BuildReporter {
        var stages = plan.projects.map { BuildReporter.Stage(name: $0.project.name, text: "Building \($0.project.name)", version: ProjectBuilder.version(of: $0)) }
        if plan.appleKexts != nil { stages.append(.init(name: Self.collection, text: "Joining the kernel collection")) }
        if makesInstaller(for: plan) {
            stages += InstallerBuild.stages.map { .init(name: $0, text: "Making the \($0.prefix(1).lowercased() + $0.dropFirst())") }
            if case .drive(let drive) = plan.destination { 
                stages += [.init(name: BuildTimes.writing(inBoard: drive.isInBoard), text: InstallerBuild.writingText), .init(name: Self.verifying(drive), text: InstallerBuild.verifyingText, isVerifying: true)]
            }
        }
        return BuildReporter(stages, times: BuildTimes(work.root.appending(path: "Durations.json")), send: send)
    }

    private func build(_ plan: BuildPlan, on hold: DriveHold?, _ reporter: BuildReporter) async throws {
        // A compiler says nothing for minutes, and the bar has to move all the same
        let ticker = Task { while !Task.isCancelled { reporter.tick(); try? await Task.sleep(for: .seconds(1)) } }
        defer { ticker.cancel() }
        await AttachedImage.closeLeftovers(below: work.root, tools: DiskTools(log: work.log(of: "Drives")))
        // Said now, and not after an hour of building
        if let twice = Self.madeTwice(plan.projects) { throw Failure(errorDescription: "“\(twice.file)” comes from \(twice.projects.formatted()). Only one of them can be used.") }
        try? FileManager.default.removeItem(at: work.parts)
        try work.create()
        let environment = Self.environment(plan, work)
        for item in plan.projects {
            let builder = ProjectBuilder(item: item, work: work, environment: environment), name = item.project.name
            // A drive that is gone comes back as another one: nobody has to wait for the end of the build to hear it
            try await hold?.check()
            try builder.prepareLog()
            if case .folder = item.source { reporter.begin(name, text: "Copying \(name)") } else { reporter.begin(name, text: "Downloading \(name)") }
            try await builder.fetch()
            reporter.begin(name)
            // The loader is made together with the start file
            if item.project.maker != .loader {
                try await builder.build()
                try builder.collect()
            }
        }
        if let appleKexts = plan.appleKexts {
            reporter.begin(Self.collection)
            try await join(plan, appleKexts, environment)
        }
        guard makesInstaller(for: plan) else {
            try FilesForMacOS(plan: plan, parts: work.parts).make()
            return reporter.finish()
        }
        let settings: ImageSettings, folder = work.root.appending(path: "Drive"), manager = FileManager.default
        switch plan.destination {
        case .images(let chosen): settings = chosen
        case .drive(let drive):
            // An image of its own for each drive: no two have the same identifiers. It isn't kept
            try? manager.removeItem(at: folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            settings = ImageSettings(size: .custom, customBytes: String(drive.size), folder: folder)
        }
        defer { if hold != nil { try? manager.removeItem(at: folder) } }
        let image = try await InstallerBuild(plan: plan, settings: settings, work: work, environment: environment).make { name, share in
            reporter.begin(name)
            if share > 0 { reporter.report(share) }
        }
        if let hold, case .drive(let drive) = plan.destination {
            reporter.begin(BuildTimes.writing(inBoard: drive.isInBoard))
            let isVerified = try await hold.write(image, begin: { reporter.touchDrive() }, reader: Self.reader(drive), skip: { skip.value }) { share in
                // The first half is writing, the second reading back
                if share >= 0.5 { reporter.begin(Self.verifying(drive)) }
                reporter.report(share >= 0.5 ? 2 * share - 1 : 2 * share)
            }
            return reporter.finish(isVerified: isVerified)
        }
        reporter.finish()
    }

    private func join(_ plan: BuildPlan, _ appleKexts: [String], _ environment: [String: String]) async throws {
        guard let kit = plan.components[.kernelDebugKit], let build = kit.build else { throw KernelCollection.Failure(what: "the build of the Kernel Debug Kit isn’t known.") }
        let parts = try FileManager.default.contentsOfDirectory(at: work.parts, includingPropertiesForKeys: nil)
        guard let kernel = parts.first(where: { $0.lastPathComponent.hasPrefix("kernel.") }) else { throw KernelCollection.Failure(what: "there is no kernel.") }
        let log = work.log(of: "KernelCollection")
        try Data().write(to: log)
        let kexts = parts.filter { $0.pathExtension == "kext" }
        func make(_ name: String, _ kexts: [URL], _ appleKexts: [String], _ part: MacOSFile.KernelPart?) async throws {
            try await KernelCollection(kernel: kernel, kexts: kexts, appleKexts: appleKexts, kit: kit.url, build: build, output: work.parts.appending(path: name), environment: environment, log: log,
                                       isForInstaller: plan.isForInstaller, part: part, leftOut: Set(plan.leftOut.map(\.identifier))).make()
        }
        // Two only if this version of the loader can read the second one
        guard plan.isForInstaller, let collections = plan.collections, let recovery = collections[.recovery], let everyday = collections[.everyday], let form = LoaderBuilder.recoveryForm(of: work.source(of: "planckBoot")) else {
            return try await make(InstallerBuild.collection, kexts, appleKexts, nil)
        }
        guard form == StartImage.form else { throw KernelCollection.Failure(what: "this version of planckBoot reads Recovery’s drivers in another form than this app writes.") }
        try await make(InstallerBuild.collection, kexts.filter { !everyday.without.contains($0.lastPathComponent) }, everyday.appleKexts, .everyday)
        try await make(InstallerBuild.recoveryCollection, kexts.filter { !recovery.without.contains($0.lastPathComponent) }, recovery.appleKexts, .recovery)
    }

    /// Nothing of the user's own settings: a build has to give the same everywhere.
    static func environment(_ plan: BuildPlan, _ work: WorkFolder) -> [String: String] {
        var environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8", "SHELL": "/bin/bash"]
        // The device trees are made with adtc, which is built before them. macOS's own programs come before Homebrew's of the same name
        environment["PATH"] = [work.parts.path, "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin"].joined(separator: ":")
        if let xcode = plan.components[.xcode] { environment["DEVELOPER_DIR"] = xcode.url.appending(path: "Contents/Developer").path }
        if let kit = plan.components[.kernelDebugKit] { environment["KDKROOT"] = kit.url.path; environment["KDK"] = kit.url.path }
        return environment
    }
}

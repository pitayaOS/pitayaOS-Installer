import CryptoKit
import Foundation
import Testing
@testable import pitayaOS_Installer

/// A made-up graphics bundle, app and install.sh in a folder of their own.
nonisolated private struct Fixture {
    let folder = URL.temporaryDirectory.appending(path: "setup tests \(UUID().uuidString)")
    var bundle: URL { folder.appending(path: "BroadcomV3D71MTLDriver.bundle") }
    var app: URL { folder.appending(path: "Pi Settings.app") }
    var script: URL { folder.appending(path: "install.sh") }
    var log: URL { folder.appending(path: "log") }
    static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
    /// Its path needs both fields of an archive's name.
    static let long = "Contents/Resources/Programs/" + String(repeating: "a", count: 70) + ".v3dc"

    /// - Parameter code: a leaf function has no signed pointers, one that calls another has.
    init(code: String = "int one(void) { return 1; }", models: [String] = ["RaspberryPi5,1", "VirtualMac2,1"], script text: String = Fixture.goodScript) async throws {
        try write("", "log")
        try write(code, "code.c")
        try write(text, "install.sh")
        try write("1\n", "FORMAT")
        try write("a program", "BroadcomV3D71MTLDriver.bundle/\(Self.long)")
        try write("of Finder", "BroadcomV3D71MTLDriver.bundle/Contents/Resources/.DS_Store")
        try write("words", "Pi Settings.app/Contents/Resources/words.txt")
        try FileManager.default.createSymbolicLink(atPath: app.appending(path: "Contents/Resources/link.txt").path, withDestinationPath: "words.txt")
        try list(["CFBundleExecutable": "BroadcomV3D71MTLDriver", "CFBundleIdentifier": "test.bundle", "CFBundlePackageType": "BNDL"], in: bundle)
        try list(["CFBundleExecutable": "Pi Settings", "CFBundleIdentifier": "test.app", "CFBundlePackageType": "APPL",
                  "UTExportedTypeDeclarations": [["UTTypeIdentifier": "test.type", "UTTypeTagSpecification": ["com.apple.device-model-code": models]]]], in: app)
        for program in [bundle.appending(path: "Contents/MacOS/BroadcomV3D71MTLDriver"), app.appending(path: "Contents/MacOS/Pi Settings")] {
            try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await run(["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", "-arch", "arm64e", "-O1", "-bundle", "code.c", "-o", program.path])
        }
        for item in [bundle, app] { try await run(["/usr/bin/codesign", "--force", "--sign", "-", item.path]) }
    }

    static let goodScript = """
        #!/bin/bash
        set -euo pipefail
        (cd "$1/files" && shasum -a 256 -c --quiet ../SUMS)
        [ ! -d "$1/files/usr" ] || cp -R "$1/files/usr/local/"* "$2/usr/local/"
        cp -R "$1/files/Library/GPUBundles/"* "$2/Library/GPUBundles/"; cp -R "$1/files/Applications/"* "$2/Applications/"
        """

    func write(_ text: String, _ path: String) throws {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func list(_ info: [String: Any], in bundle: URL) throws { try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appending(path: "Contents/Info.plist")) }

    func run(_ arguments: [String]) async throws { try await Command(arguments: arguments, folder: folder, environment: Self.environment, log: log).run() }

    func package(name: String = "V3D 1, test", helper: FilmHelper? = nil, shaders: ShaderHelper? = nil, commands: SetupPackage.Commands? = nil, model: String = "RaspberryPi5,1") -> SetupPackage {
        SetupPackage(metalBundle: bundle, settingsApp: app, model: model, filmHelper: helper, shaderHelper: shaders, commands: commands, installScript: script, format: folder.appending(path: "FORMAT"), name: name, work: folder, log: log)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// Unpacks with macOS's own programs, changes the archive's bytes and packs again.
nonisolated private func changed(_ package: Data, in folder: URL, _ change: (inout Data) -> Void) async throws -> Data {
    let file = folder.appending(path: "changed.tar"), packed = folder.appending(path: "changed.tar.gz"), log = folder.appending(path: "log")
    try? FileManager.default.removeItem(at: file)
    try package.write(to: packed)
    try await Command(arguments: ["/usr/bin/gunzip", "-f", packed.path], folder: folder, environment: Fixture.environment, log: log).run()
    var archive = try Data(contentsOf: file)
    change(&archive)
    try archive.write(to: file)
    try await Command(arguments: ["/usr/bin/gzip", "-f", file.path], folder: folder, environment: Fixture.environment, log: log).run()
    return try Data(contentsOf: packed)
}

/// Makes the sums of all headers right again after a change.
nonisolated private func mendHeaders(_ archive: inout Data) {
    var at = 0
    while at + 512 <= archive.count, archive[at] != 0 {
        let size = Int(String(decoding: archive[at + 124..<at + 135], as: UTF8.self), radix: 8) ?? 0
        archive.replaceSubrange(at + 148..<at + 156, with: Data(repeating: 0x20, count: 8))
        let sum = archive[at..<at + 512].reduce(0) { $0 + Int($1) }
        archive.replaceSubrange(at + 148..<at + 154, with: Data(String(format: "%06lo", sum).utf8))
        archive[at + 154] = 0
        at += 512 + (size + 511) & ~511
    }
}

struct SetupPackageTests {
    @Test func packageHasAllAndNothingElse() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let package = try await fixture.package().make(), paths = try SetupPackage.check(package)
        #expect(paths.contains("Library/GPUBundles/BroadcomV3D71MTLDriver.bundle/\(Fixture.long)") && paths.contains("Applications/Pi Settings.app/Contents/Resources/words.txt"))
        #expect(!paths.contains { $0.contains(".DS_Store") || $0.contains("BroadcomBCM2712HEVC") })
        #expect(paths == paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        #expect(try await fixture.package().make() == package, "the same parts give the same package")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path).filter { $0.hasPrefix(".setup") }.isEmpty)

        // macOS's own tar reads it the same way
        let file = fixture.folder.appending(path: "package.tgz"), output = fixture.folder.appending(path: "list")
        try package.write(to: file)
        try await Command(arguments: ["/usr/bin/tar", "-tvzf", file.path], folder: fixture.folder, environment: Fixture.environment, log: fixture.log, output: output).run()
        let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
        #expect(lines.allSatisfy { $0.contains(" root ") && $0.contains(" wheel ") })
        #expect(lines.contains { $0.hasPrefix("l") && $0.hasSuffix("link.txt -> words.txt") })
        #expect(lines.contains { $0.hasPrefix("-rwxr-xr-x") && $0.hasSuffix("MacOS/Pi Settings") })
        #expect(lines.count(where: { $0.hasPrefix("-") }) == paths.count + 5)
        // Another format: the job on the board would refuse the package, three starts long
        try fixture.write("2\n", "FORMAT")
        await #expect(throws: SetupPackage.Failure.self) { try await fixture.package().make() }
    }

    /// Without it nobody could say later what an update has to have. And nothing in it may say whose board it is.
    @Test func recordOfTheInstallation() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let lists = OldLists.distribution, board = try #require(lists.boards.first { $0.id == "pi5" }), list = try #require(lists.macOS.first), needs = BuildNeeds(list: list, board: board, values: [:])
        let own = try #require(needs.projects.first?.name)
        let plan = BuildPlan(board: board, values: [:], components: [:], needs: needs, sources: { $0.name == own ? .folder("/Users/somebody/\($0.name)") : .release }, release: "0.1", isListedMacOS: true, runsAnyProgram: false,
                             firstSettings: FirstSettings(computerName: "Somebody’s Pi", wifiName: "Home", wifiPassword: "password"), lists: .init(from: "GitHub", tag: "0.1", commit: String(repeating: "a", count: 40)), destination: .images(ImageSettings()))
        let record = Installation(plan: plan, version: "26.5", build: "25F71", longVersion: "25.6.71.0.0,0", model: "RaspberryPi5,1", set: 1)
        #expect(record.projects[own] == .init(commit: nil, own: true) && record.projects.count == needs.projects.count && record.projects.values.count { $0.commit != nil } == needs.projects.count { $0.name != own && $0.commit != nil })
        #expect(record.options.count == board.options.count && record.options["nvram"] != nil && record.release == "0.1, changed" && record.board == "pi5")
        var package = fixture.package()
        package.installation = record
        let data = try await package.make(), paths = try SetupPackage.check(data)
        #expect(paths.contains(Installation.place))
        try data.write(to: fixture.folder.appending(path: "p.tgz"))
        try await fixture.run(["/usr/bin/tar", "-xzf", fixture.folder.appending(path: "p.tgz").path, "-C", fixture.folder.path])
        let text = try String(contentsOf: fixture.folder.appending(path: "package/files/\(Installation.place)"), encoding: .utf8), places = try String(contentsOf: fixture.folder.appending(path: "package/PLACES"), encoding: .utf8)
        #expect(try JSONDecoder().decode(Installation.self, from: Data(text.utf8)) == record && places.contains("file\t/\(Installation.place)\t644\n"))
        for secret in ["Somebody", "somebody", "Home", "password", "/Users"] { #expect(!text.contains(secret), "\(secret)") }
    }

    @Test func helperComesWithItsLaunchdFile() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.write("int main(void) { return 0; }", "main.c")
        try await fixture.run(["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", "main.c", "-o", "helper"])
        func job(_ label: String, _ place: String) throws { try PropertyListSerialization.data(fromPropertyList: ["Label": label, "ProgramArguments": [place]] as [String: Any], format: .xml, options: 0).write(to: fixture.folder.appending(path: "helper.plist")) }
        let helper = FilmHelper(program: fixture.folder.appending(path: "helper"), launchdFile: fixture.folder.appending(path: "helper.plist"))
        // One that launchd wouldn't find, or that macOS wouldn't start, is noticed here
        for (label, place) in [("another", "/\(FilmHelper.place)"), (FilmHelper.label, "/usr/bin/true")] {
            try job(label, place)
            #expect(throws: FilmHelper.Failure.self) { try helper.check() }
        }
        try job(FilmHelper.label, "/\(FilmHelper.place)")
        #expect(throws: FilmHelper.Failure.self) { try FilmHelper(program: fixture.folder.appending(path: "main.c"), launchdFile: helper.launchdFile).check() }
        let paths = try await SetupPackage.check(fixture.package(helper: helper).make())
        #expect(paths.contains(FilmHelper.place) && paths.contains(FilmHelper.launchdPlace))
        // What PitayaSetup's install.sh is told to do. launchd's file comes behind the program that it names
        let file = fixture.folder.appending(path: "package.tgz")
        try await fixture.package(helper: helper).make().write(to: file)
        let places = String(decoding: try #require(Tool.run("/usr/bin/tar", ["-xzOf", file.path, "package/PLACES"])), as: UTF8.self)
        #expect(places == """
            needs\t/Library/GPUBundles
            folder\t/Library/GPUBundles/BroadcomV3D71MTLDriver.bundle\tsigned
            folder\t/Applications/Pi Settings.app
            file\t/\(FilmHelper.place)\t755
            file\t/\(FilmHelper.launchdPlace)\t644
            setting\t/Library/Preferences/.GlobalPreferences.plist\tCAEnableIOSurfaceCompression\tbool\tfalse
            setting\t/Library/Preferences/.GlobalPreferences.plist\tCAEnableFramebufferCompression\tbool\tfalse

            """)
    }

    /// Without it the setup of macOS 27 ends with an error.
    @Test func whatCompilesAheadComesWithItsLaunchdFile() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try fixture.write("int main(void) { return 0; }", "main.c")
        try await fixture.run(["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", "main.c", "-o", ShaderHelper.programName])
        let helper = ShaderHelper(program: fixture.folder.appending(path: ShaderHelper.programName), launchdFile: fixture.folder.appending(path: ShaderHelper.launchdName))
        func job(_ place: String, starts: Bool = true) throws { try PropertyListSerialization.data(fromPropertyList: ["Label": ShaderHelper.label, "ProgramArguments": [place], "RunAtLoad": starts] as [String: Any], format: .xml, options: 0).write(to: helper.launchdFile) }
        try job("/usr/bin/true")
        #expect(throws: ShaderHelper.Failure.self) { try helper.check() }
        try job("/\(ShaderHelper.place)", starts: false)
        #expect(throws: ShaderHelper.Failure.self) { try helper.check() }
        try job("/\(ShaderHelper.place)")
        let file = fixture.folder.appending(path: "package.tgz")
        try await fixture.package(shaders: helper).make().write(to: file)
        #expect(try SetupPackage.check(Data(contentsOf: file)).contains(ShaderHelper.place))
        let places = String(decoding: try #require(Tool.run("/usr/bin/tar", ["-xzOf", file.path, "package/PLACES"])), as: UTF8.self)
        #expect(places.contains("file\t/\(ShaderHelper.place)\t755\nfile\t/\(ShaderHelper.launchdPlace)\t644\n"))
        // The kernel takes it by its fingerprint, as the graphics files that it loads
        #expect(try TrustedList.fingerprints(of: helper.program).count == 1)
    }

    @Test func readyProgramsAreCounted() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        #expect(SetupPackage.readyPrograms(in: fixture.bundle) == 1)
        try fixture.write("x", "BroadcomV3D71MTLDriver.bundle/Contents/Resources/Programs/b.v3dc-10")
        try fixture.write("x", "BroadcomV3D71MTLDriver.bundle/Contents/Resources/Programs/.DS_Store")
        #expect(SetupPackage.readyPrograms(in: fixture.bundle) == 2)
        #expect(SetupPackage.readyPrograms(in: fixture.app) == 0)
    }

    /// PiUtilities' folder is taken whole, by its own list.
    @Test func commandsGoWhereTerminalLooks() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let manager = FileManager.default, commands = SetupPackage.Commands(folder: fixture.folder.appending(path: "install"), sums: fixture.folder.appending(path: "install.sha256"))
        func put(_ path: String, _ text: String, _ mode: Int) throws {
            try fixture.write(text, "install/\(path)")
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: commands.folder.appending(path: path).path)
        }
        func list() async throws { try await fixture.run(["/bin/bash", "-c", "cd install && find . -type f | sed 's,^./,,' | LC_ALL=C sort | tr '\\n' '\\0' | xargs -0 shasum -a 256 > ../install.sha256"]) }
        func fails(_ what: String) async throws { await #expect(throws: SetupPackage.Failure.self, "\(what)") { try await fixture.package(commands: commands).make() } }
        try put("usr/local/bin/raspi-config", "#!/bin/bash\necho script\n", 0o755)
        try put("usr/local/share/doc/raspi-config/LICENSE", "a licence", 0o644)
        try put("usr/local/libexec/PiUtilities/start-partition.sh", "echo helper", 0o644)
        try fixture.write("int main(void) { return 0; }", "main.c")
        try await fixture.run(["/usr/bin/xcrun", "--sdk", "macosx", "clang", "-arch", "arm64", "main.c", "-o", "install/usr/local/bin/vcgencmd"])
        try await list()
        let file = fixture.folder.appending(path: "package.tgz"), package = try await fixture.package(commands: commands).make()
        #expect(try Set(SetupPackage.check(package)).isSuperset(of: ["usr/local/bin/vcgencmd", "usr/local/bin/raspi-config", "usr/local/share/doc/raspi-config/LICENSE"]))
        try package.write(to: file)
        let places = String(decoding: try #require(Tool.run("/usr/bin/tar", ["-xzOf", file.path, "package/PLACES"])), as: UTF8.self)
        #expect(places.contains("""
            file\t/usr/local/libexec/PiUtilities/start-partition.sh\t644
            file\t/usr/local/share/doc/raspi-config/LICENSE\t644
            file\t/usr/local/bin/raspi-config\t755
            file\t/usr/local/bin/vcgencmd\t755
            setting\t
            """))

        // One more than listed, one that was changed, and one that is missing
        try put("usr/local/bin/more", "#!/bin/bash\n", 0o755)
        try await fails("not listed")
        try await list()
        #expect(try await SetupPackage.check(fixture.package(commands: commands).make()).contains("usr/local/bin/more"))
        try put("usr/local/bin/more", "#!/bin/bash\necho other\n", 0o755)
        try await fails("changed")
        try manager.removeItem(at: commands.folder.appending(path: "usr/local/bin/more"))
        try await fails("missing")
        // Listed, but not to be put onto a drive
        for (path, text, mode) in [("etc/sudoers.d/ours", "x", 0o644), ("usr/bin/ours", "#!/bin/bash\n", 0o755), ("usr/local/bin/ours", "#!/bin/bash\n", 0o777), ("usr/local/bin/ours", "#!/bin/bash\n", 0o4755), ("usr/local/bin/ours", "no program", 0o755)] {
            try put(path, text, mode)
            try await list()
            try await fails(path)
            try manager.removeItem(at: commands.folder.appending(path: path))
            if path.hasPrefix("etc") { try manager.removeItem(at: commands.folder.appending(path: "etc")) }
            if path.hasPrefix("usr/bin") { try manager.removeItem(at: commands.folder.appending(path: "usr/bin")) }
        }
        try manager.createSymbolicLink(atPath: commands.folder.appending(path: "usr/local/bin/link").path, withDestinationPath: "/etc")
        try await list()
        try await fails("link")
        try manager.removeItem(at: commands.folder.appending(path: "usr/local/bin/link"))
        #expect(try await fixture.package(commands: commands).make() == package)
        // The settings for macOS: launchd's file last, as it names the script
        var chosen = fixture.package(commands: commands)
        chosen.firstSettings = FirstSettings(computerName: "Kitchen Pi", remoteLogin: .password)
        try await chosen.make().write(to: file)
        #expect(String(decoding: try #require(Tool.run("/usr/bin/tar", ["-xzOf", file.path, "package/PLACES"])), as: UTF8.self).contains("""
            file\t/\(FirstSettings.listPlace)\t644
            file\t/\(FirstSettings.scriptPlace)\t644
            file\t/\(FirstSettings.launchdPlace)\t644
            setting\t
            """))
        chosen.commands = nil
        await #expect(throws: SetupPackage.Failure.self, "its script needs raspi-config") { try await chosen.make() }
        // An install.sh that leaves them out is noticed on the Mac
        try fixture.write(Fixture.goodScript.replacing("[ ! -d", with: "true || [ ! -d"), "install.sh")
        try await fails("install.sh")
    }

    /// Without a certificate, a program with the hardened runtime can't load libraries that have none either.
    @Test func hardenedSettingsAppIsRefused() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        #expect(!SetupPackage.isHardenedWithoutCertificate(fixture.app))
        try await fixture.run(["/usr/bin/codesign", "-f", "-s", "-", "-o", "runtime", fixture.app.path])
        #expect(SetupPackage.isHardenedWithoutCertificate(fixture.app))
        await #expect(throws: SetupPackage.Failure.self) { try await fixture.package().make() }
    }

    @Test func sumIsAsShasumWritesIt() {
        let sum = SetupPackage.sum(Data("abc".utf8))
        #expect(sum == Data("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  package.tgz\n".utf8) && sum.count == 78)
    }

    @Test func appHasToKnowThePi() async throws {
        let fixture = try await Fixture(models: ["RaspberryPi5,1"])
        defer { fixture.remove() }
        _ = try await fixture.package().make()
        let failure = await #expect(throws: SetupPackage.Failure.self) { try await fixture.package(model: "VirtualMac2,1").make() }
        #expect(failure?.what.contains("VirtualMac2,1") == true)
    }

    @Test func bundleForAMacIsRefused() async throws {
        let fixture = try await Fixture(code: "__attribute__((noinline)) int two(int *a) { return a[0] + a[1]; } int one(void) { int a[2] = {1, 2}; return two(a) + 1; }")
        defer { fixture.remove() }
        let failure = await #expect(throws: SetupPackage.Failure.self) { try await fixture.package().make() }
        #expect(failure?.what.contains("for a Mac") == true)
        // Damaged in every way: an error, never a crash
        let program = fixture.bundle.appending(path: "Contents/MacOS/BroadcomV3D71MTLDriver"), good = try Data(contentsOf: program)
        for count in [0, 3, 7, 30, 16384, 16400, 17000] {
            try good.prefix(count).write(to: program)
            await #expect(throws: SetupPackage.Failure.self) { try await fixture.package().make() }
        }
    }

    @Test func scriptAndSignaturesAreTried() async throws {
        let failing = try await Fixture(script: "#!/bin/bash\nexit 1\n")
        defer { failing.remove() }
        await #expect(throws: SetupPackage.Failure.self) { try await failing.package().make() }
        let unsigned = try await Fixture()
        defer { unsigned.remove() }
        try unsigned.write("other words", "Pi Settings.app/Contents/Resources/words.txt")
        let failure = await #expect(throws: SetupPackage.Failure.self) { try await unsigned.package().make() }
        #expect(failure?.what.contains("signature") == true)
        await #expect(throws: SetupPackage.Failure.self) { try await unsigned.package(name: "two\nlines").make() }
    }

    @Test func damagedPackagesAreRefused() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let package = try await fixture.package().make(), folder = fixture.folder
        for count in [0, 1, 9, 10, 18, package.count / 2, package.count - 1] { #expect(throws: SetupPackage.Failure.self) { try SetupPackage.check(package.prefix(count)) } }
        #expect(throws: SetupPackage.Failure.self) { try SetupPackage.check(package + Data([0])) }
        for place in stride(from: 10, to: package.count, by: max(1, package.count / 40)) {
            var broken = package
            broken[place] ^= 0x10
            #expect(throws: SetupPackage.Failure.self) { try SetupPackage.check(broken) }
        }

        #expect(try await SetupPackage.check(changed(package, in: folder, mendHeaders)) == SetupPackage.check(package))
        func isRefused(_ from: String, _ to: String) async throws {
            #expect(from.utf8.count == to.utf8.count)
            let other = try await changed(package, in: folder) { archive in
                while let range = archive.range(of: Data(from.utf8)) { archive.replaceSubrange(range, with: Data(to.utf8)) }
                mendHeaders(&archive)
            }
            #expect(throws: SetupPackage.Failure.self, "\(from) as \(to)") { try SetupPackage.check(other) }
        }
        try await isRefused("a program", "a Program")            // another content
        for (name, other) in [("NAME", "name"), ("PLACES", "places"), ("FORMAT", "format")] { try await isRefused("package/\(name)", "package/\(other)") }   // files that the job needs
        try await isRefused("words.txt\0", "/etc/hos\0\0")       // a link out of the package
        try await isRefused("root\0", "user\0")                  // another owner
        // In the graphics bundle, too, which lies one folder deeper than an app: a link that ends beside it
        try fixture.write("", "BroadcomV3D71MTLDriver.bundle/Contents/Resources/target")
        try FileManager.default.createSymbolicLink(atPath: fixture.bundle.appending(path: "Contents/Resources/link").path, withDestinationPath: "../Resources/target")
        try await fixture.run(["/usr/bin/codesign", "--force", "--sign", "-", fixture.bundle.path])
        let linked = try await fixture.package().make(), outside = try await changed(linked, in: folder) { archive in
            while let range = archive.range(of: Data("../Resources/target\0".utf8)) { archive.replaceSubrange(range, with: Data("../../../other.file\0".utf8)) }
            mendHeaders(&archive)
        }
        #expect(throws: SetupPackage.Failure.self) { try SetupPackage.check(outside) }
        #expect(try SetupPackage.check(linked).count == SetupPackage.check(package).count + 1)
        try await isRefused("Contents/Resources/words.txt", "Contents/../../../.words.txt")   // a file out of the package
        // The archive ends in the middle of a file
        let half = try await changed(package, in: folder) { $0 = $0.prefix($0.count / 2) }
        #expect(throws: SetupPackage.Failure.self) { try SetupPackage.check(half) }
    }

    /// The fingerprints are those that codesign shows, for each kind of processor.
    @Test func trustedListHasTheirFingerprints() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let list = try TrustedList.make(of: [fixture.bundle])
        #expect(TrustedList.isRight(list) && list.count == 24 + 2 * 24)
        for processor in ["arm64", "arm64e"] {
            let shown = Process(), pipe = Pipe()
            (shown.executableURL, shown.arguments, shown.standardError) = (URL(filePath: "/usr/bin/codesign"), ["-dvvv", "-a", processor, fixture.bundle.path], pipe)
            try shown.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), hash = try #require(text.firstMatch(of: /\nCDHash=([0-9a-f]{40})\n/)?.1)
            #expect(list.map { String(format: "%02x", $0) }.joined().contains(hash + "02000000"), "\(processor)")
        }
        #expect(try TrustedList.make(of: [fixture.bundle, fixture.bundle]) == list && TrustedList.make(of: [fixture.app, fixture.bundle]).count == 24 + 4 * 24)
        // Changed after it was signed, or nothing in it
        try fixture.write("other words", "Pi Settings.app/Contents/Resources/words.txt")
        #expect(throws: TrustedList.Failure.self) { try TrustedList.make(of: [fixture.app]) }
        #expect(throws: TrustedList.Failure.self) { try TrustedList.make(of: [fixture.folder.appending(path: "code.c")]) }
        #expect(throws: TrustedList.Failure.self) { try TrustedList.make(of: [fixture.folder.appending(path: "nothing")]) }
    }
}

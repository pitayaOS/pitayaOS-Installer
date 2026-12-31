import CryptoKit
import Foundation
import Security
import zlib

/// What the installed macOS gets from us before its setup is drawn: the graphics files, the film decoder's helper and Pi Settings.
/// The package lies on FIRMWARE. PitayaSetup.kext starts the job that compares it, unpacks it and runs install.sh. What it looks like is written in Format.md of the project PitayaSetup.
nonisolated struct SetupPackage: Sendable {
    /// BroadcomV3D71MTLDriver.bundle in its form for the Pi. It has to come from the same build as the graphics kext: nothing else tells whether the two fit.
    let metalBundle: URL
    /// As it was built and signed.
    let settingsApp: URL
    /// What the installed macOS calls the machine: the name in its device tree.
    let model: String
    /// Only if the film decoder's kexts are in the collection: without them the helper ends at once, and macOS starts it again every second, for ever.
    let filmHelper: FilmHelper?
    /// Only for the versions of macOS whose lists have it: 27.
    var shaderHelper: ShaderHelper?
    /// Programs for Terminal, such as raspi-config, with their helpers and licences.
    var commands: Commands?
    /// What the user has chosen for the new macOS, and the script that sets it.
    var firstSettings = FirstSettings()
    var firstSettingsScript = FirstSettings.script, wifiScript = FirstSettings.wifiScript
    /// What is installed, for a later update.
    var installation: Installation?
    /// These two come from PitayaSetup: its install.sh, and the file with the number of the format.
    let installScript, format: URL
    /// One line that says what is inside. macOS keeps it when all is in place.
    let name: String
    let work: URL
    let log: URL

    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The package with the graphics files and Pi Settings couldn’t be made: \(what)" }
    }

    /// The two files on FIRMWARE. The job looks for them under these names.
    static let path = "pitaya-setup/package.tgz", sumPath = "pitaya-setup/SHA256"
    /// The format that this app writes. The job on the board refuses any other.
    static let formatNumber = "1"
    /// A new macOS has had no job yet.
    static let jobNumber = 1
    /// PiUtilities lays them out as they belong on the drive, and lists them with their checksums. So the app has no names of its own, and none is forgotten when one is added.
    struct Commands: Hashable, Sendable {
        /// With usr/local in it.
        let folder: URL
        /// As shasum prints it.
        let sums: URL
        /// Of a new macOS everything below it is ours. /etc/paths has its bin, so every Terminal finds them.
        static let place = "usr/local/"
    }

    private static let bundlePlace = "Library/GPUBundles/BroadcomV3D71MTLDriver.bundle"

    /// The same parts always give the same package.
    @concurrent func make() async throws -> Data {
        guard !name.isEmpty, name.utf8.allSatisfy({ (32...126).contains($0) }) else { throw Failure(what: "its name has to be one line of plain letters.") }
        guard (try? String(contentsOf: format, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.formatNumber else { throw Failure(what: "this version of PitayaSetup wants another format than this app writes.") }
        // An app that doesn't know the name says “Not This Mac” on the board
        guard try Self.models(of: settingsApp).contains(model) else { throw Failure(what: "this version of “\(settingsApp.lastPathComponent)” doesn’t know a Raspberry Pi that macOS calls “\(model)”. A newer one is needed.") }
        // Its two libraries have no certificate, and with this protection macOS would not let it load them
        guard !Self.isHardenedWithoutCertificate(settingsApp) else { throw Failure(what: "“\(settingsApp.lastPathComponent)” couldn’t load its own libraries: it is signed with the hardened runtime, but without a certificate.") }
        try Self.checkForPi(metalBundle)

        var files = try Self.read(metalBundle, as: Self.bundlePlace)
        files.merge(try Self.read(settingsApp, as: "Applications/\(settingsApp.lastPathComponent)")) { $1 }
        if let filmHelper {
            try filmHelper.check()
            files[FilmHelper.place] = .file(try Data(contentsOf: filmHelper.program), isProgram: true)
            files[FilmHelper.launchdPlace] = .file(try Data(contentsOf: filmHelper.launchdFile), isProgram: false)
        }
        if let shaderHelper {
            try shaderHelper.check()
            files[ShaderHelper.place] = .file(try Data(contentsOf: shaderHelper.program), isProgram: true)
            files[ShaderHelper.launchdPlace] = .file(try Data(contentsOf: shaderHelper.launchdFile), isProgram: false)
        }
        let commands = try self.commands.map(Self.read) ?? [:]
        for (path, entry) in commands { files[path] = entry }
        if !firstSettings.isEmpty {
            // Its script calls this one
            guard firstSettings.problem == nil, commands["\(Commands.place)bin/raspi-config"] != nil, let script = firstSettingsScript else { throw Failure(what: "the settings for macOS can’t be used.") }
            files[FirstSettings.listPlace] = .file(Data(firstSettings.list.utf8), isProgram: false)
            files[FirstSettings.scriptPlace] = .file(try Data(contentsOf: script), isProgram: false)
            files[FirstSettings.launchdPlace] = .file(try FirstSettings.launchdFile(), isProgram: false)
            if firstSettings.wifiFile != nil {
                guard let wifiScript else { throw Failure(what: "the script for Wi-Fi is missing.") }
                files[FirstSettings.wifiScriptPlace] = .file(try Data(contentsOf: wifiScript), isProgram: false)
            }
        }
        if let installation { files[Installation.place] = .file(try installation.data, isProgram: false) }
        var entries: [String: Entry] = ["install.sh": .file(try Data(contentsOf: installScript), isProgram: false), "NAME": .file(Data("\(name)\n".utf8), isProgram: false), "SUMS": .file(try Self.sums(files), isProgram: false),
                                        "FORMAT": .file(Data("\(Self.formatNumber)\n".utf8), isProgram: false), "PLACES": .file(Data(places(commands).utf8), isProgram: false)]
        for (path, entry) in files { entries["files/\(path)"] = entry }
        let package = try Self.gzip(Self.archive(entries))
        guard try Self.check(package).count == files.values.count(where: \.isFile) else { throw Failure(what: "a file is missing in it.") }
        try await rehearse(package)
        return package
    }

    /// What is to be done, in this order: one thing in each line, with a tab between its fields.
    private func places(_ commands: [String: Entry]) -> String {
        var lines = [["needs", "/Library/GPUBundles"], ["folder", "/\(Self.bundlePlace)", "signed"],
                     // Without "signed": it carries a certificate, and so early macOS can't judge one
                     ["folder", "/Applications/\(settingsApp.lastPathComponent)"]]
        // launchd's file behind the program that it names
        if filmHelper != nil { lines += [["file", "/\(FilmHelper.place)", "755"], ["file", "/\(FilmHelper.launchdPlace)", "644"]] }
        if shaderHelper != nil { lines += [["file", "/\(ShaderHelper.place)", "755"], ["file", "/\(ShaderHelper.launchdPlace)", "644"]] }
        // The helpers first: a command that is there finds its own
        lines += commands.keys.sorted { ($0.hasPrefix("\(Commands.place)bin/") ? 1 : 0, $0) < ($1.hasPrefix("\(Commands.place)bin/") ? 1 : 0, $1) }.map { path in
            ["file", "/\(path)", commands[path]?.isProgram == true ? "755" : "644"]
        }
        if !firstSettings.isEmpty { lines += ([FirstSettings.listPlace, FirstSettings.scriptPlace] + (firstSettings.wifiFile == nil ? [] : [FirstSettings.wifiScriptPlace]) + [FirstSettings.launchdPlace]).map { ["file", "/\($0)", "644"] } }
        // Behind all that it speaks of
        if installation != nil { lines.append(["file", "/\(Installation.place)", "644"]) }
        // Compressed pictures are for Apple's graphics chips only
        lines += ["CAEnableIOSurfaceCompression", "CAEnableFramebufferCompression"].map { ["setting", "/Library/Preferences/.GlobalPreferences.plist", $0, "bool", "false"] }
        return lines.map { $0.joined(separator: "\t") + "\n" }.joined()
    }

    /// How many shaders of macOS's own the graphics files bring along compiled. Without them each is compiled when it is first used, which takes up to minutes in the first starts.
    /// They are made from Apple's shaders, so the public sources have none.
    static func readyPrograms(in bundle: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: bundle.appending(path: "Contents/Resources/Programs").path)) ?? []
        return files.count { $0.contains(".v3dc") && !$0.hasPrefix(".") }
    }

    /// The files of the commands, by their paths. Some run with sudo, so nothing gets in that isn't in their list, or lies elsewhere.
    private static func read(_ commands: Commands) throws -> [String: Entry] {
        func wrong(_ what: String) -> Failure { Failure(what: "the commands for Terminal \(what)") }
        guard let list = try? String(contentsOf: commands.sums, encoding: .utf8) else { throw wrong("have no list.") }
        let manager = FileManager.default, all = try read(commands.folder, as: "")
        var files: [String: Entry] = [:]
        for (path, entry) in all {
            let path = String(path.drop { $0 == "/" }), url = commands.folder.appending(path: path)
            switch entry {
            case .folder: guard path.isEmpty || Commands.place.hasPrefix(path + "/") || path.hasPrefix(Commands.place) else { throw wrong("have a folder outside of /usr/local: “\(path)”.") }
            case .link: throw wrong("have a link among them: “\(path)”.")
            case .file(let data, _):
                guard path.hasPrefix(Commands.place) else { throw wrong("have a file outside of /usr/local: “\(path)”.") }
                guard let mode = try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, [0o755, 0o644].contains(mode) else { throw wrong("have a file with other rights than 755 or 644: “\(path)”.") }
                // macOS starts no program without a signature. A script needs none
                guard mode == 0o644 || data.starts(with: "#!".utf8) || isSigned(url) else { throw wrong("have a file that is neither a script nor a signed program: “\(path)”.") }
                files[path] = .file(data, isProgram: mode == 0o755)
            }
        }
        let found = files.map { path, entry in if case .file(let data, _) = entry { "\(hex(SHA256.hash(data: data)))  \(path)" } else { "" } }
        guard !files.isEmpty, found.sorted() == list.split(separator: "\n").map(String.init).sorted() else { throw wrong("aren’t those of their list.") }
        return files
    }

    /// What stands in the second file. 78 bytes.
    static func sum(_ package: Data) -> Data { Data("\(hex(SHA256.hash(data: package)))  package.tgz\n".utf8) }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // MARK: The parts

    private enum Entry {
        case folder, file(Data, isProgram: Bool), link(String)
        var isFile: Bool { if case .file = self { true } else { false } }
        var isProgram: Bool { if case .file(_, true) = self { true } else { false } }
    }

    /// The models of Macs that the app says it has a picture for.
    private static func models(of app: URL) throws -> Set<String> {
        guard app.pathExtension == "app", let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")), let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure(what: "“\(app.lastPathComponent)” isn’t an app.")
        }
        let types = info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        return Set(types.flatMap { type -> [String] in
            let models = (type["UTTypeTagSpecification"] as? [String: Any])?["com.apple.device-model-code"]
            return models as? [String] ?? (models as? String).map { [$0] } ?? []
        })
    }

    /// The build makes two bundles of the same name. The one for a Mac signs its pointers, which the Pi’s processor can’t: every program that draws would crash.
    private static func checkForPi(_ bundle: URL) throws {
        let strange = Failure(what: "“\(bundle.lastPathComponent)” isn’t a graphics bundle as expected.")
        guard let data = try? Data(contentsOf: bundle.appending(path: "Contents/MacOS/BroadcomV3D71MTLDriver"), options: .mappedIfSafe) else { throw strange }
        func number<T: FixedWidthInteger>(_: T.Type, _ at: Int) throws -> T {
            guard at >= 0, at <= data.count - MemoryLayout<T>.size else { throw strange }
            return data.read(T.self, at: at)
        }
        func isARM64e(_ type: UInt32, _ subtype: UInt32) -> Bool { type == 0x0100_000C && subtype & 0xFF_FFFF == 2 }
        var starts = [0]
        if try number(UInt32.self, 0).bigEndian == 0xCAFE_BABE {
            starts = try (0..<min(16, Int(number(UInt32.self, 4).bigEndian))).compactMap {
                let at = 8 + 20 * $0
                return try isARM64e(number(UInt32.self, at).bigEndian, number(UInt32.self, at + 4).bigEndian) ? Int(number(UInt32.self, at + 8).bigEndian) : nil
            }
        }
        guard let start = starts.first, try number(UInt32.self, start) == 0xFEED_FACF, try isARM64e(number(UInt32.self, start + 4), number(UInt32.self, start + 8)) else { throw strange }
        var command = start + 32
        for _ in 0..<(try number(UInt32.self, start + 16)) {
            let kind = try number(UInt32.self, command), size = try Int(number(UInt32.self, command + 4))
            guard size >= 8 else { throw strange }
            if kind == 0x19 {   // a segment with its sections
                for index in 0..<Int(try number(UInt32.self, command + 64)) {
                    let section = command + 72 + 80 * index
                    guard section + 80 <= command + size, section + 80 <= data.count else { throw strange }
                    guard data.subdata(in: section..<section + 16) == Data("__text".utf8) + Data(count: 10) else { continue }
                    let length = try number(UInt64.self, section + 40), text = try start + Int(number(UInt32.self, section + 48))
                    guard length <= UInt64(data.count), text + Int(length) <= data.count else { throw strange }
                    // retaa and retab: the end of nearly every function with signed pointers
                    let isSigned = data.withUnsafeBytes { bytes in
                        stride(from: text, to: text + Int(length) & ~3, by: 4).contains { [0xD65F_0BFF, 0xD65F_0FFF].contains(bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)) }
                    }
                    if isSigned { throw Failure(what: "the graphics bundle is the one for a Mac, not the one for the Pi.") }
                    return
                }
            }
            command += size
        }
        throw strange
    }

    /// Everything in a bundle. Finder's own files, extended attributes, owners and dates stay behind.
    private static func read(_ root: URL, as place: String) throws -> [String: Entry] {
        let manager = FileManager.default
        var entries: [String: Entry] = [:]
        func add(_ url: URL, _ path: String) throws {
            try Task.checkCancellation()
            guard !path.utf8.contains(where: { $0 < 32 || $0 == 0x5C }) else { throw Failure(what: "“\(url.lastPathComponent)” has a name that can’t stand in the list.") }
            let attributes = try manager.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                entries[path] = .folder
                for name in try manager.contentsOfDirectory(atPath: url.path) where name != ".DS_Store" && !name.hasPrefix("._") { try add(url.appending(path: name), "\(path)/\(name)") }
            case .typeRegular: entries[path] = .file(try Data(contentsOf: url), isProgram: (attributes[.posixPermissions] as? Int ?? 0) & 0o100 != 0)
            case .typeSymbolicLink: entries[path] = .link(try manager.destinationOfSymbolicLink(atPath: url.path))
            default: throw Failure(what: "“\(url.lastPathComponent)” is neither a file nor a folder.")
            }
        }
        try add(root, place)
        return entries
    }

    private static func sorted(_ paths: some Sequence<String>) -> [String] { paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } }

    /// As shasum writes it. The leading ./ has to be there: install.sh looks for it. Links have no sum.
    private static func sums(_ files: [String: Entry]) throws -> Data {
        var list = Data()
        for path in sorted(files.keys) {
            try Task.checkCancellation()
            if case .file(let data, _) = files[path] { list += Data("\(hex(SHA256.hash(data: data)))  ./\(path)\n".utf8) }
        }
        return list
    }

    // MARK: The archive, in the old form "ustar" that every tar reads

    /// Everything below the folder "package", and that folder itself.
    private static func archive(_ entries: [String: Entry]) throws -> Data {
        var all: [String: Entry] = ["package": .folder]
        for (path, entry) in entries {
            all["package/\(path)"] = entry
            var folder = ("package/\(path)" as NSString).deletingLastPathComponent
            while all[folder] == nil { all[folder] = .folder; folder = (folder as NSString).deletingLastPathComponent }
        }
        var archive = Data()
        // In this order a folder always comes before what is in it
        for path in sorted(all.keys) {
            switch all[path] {
            case .folder?: archive += try header(path + "/", mode: 0o755, type: "5")
            case .link(let target)?: archive += try header(path, mode: 0o755, type: "2", link: target)
            case .file(let data, let isProgram)?:
                archive += try header(path, mode: isProgram ? 0o755 : 0o644, type: "0", size: data.count)
                archive += data
                archive += Data(count: -data.count & 511)
            case nil: break
            }
        }
        return archive + Data(count: 1024)
    }

    private static func header(_ path: String, mode: Int, type: String, size: Int = 0, link: String = "") throws -> Data {
        let path = Array(path.utf8), long = Failure(what: "“\(String(decoding: path, as: UTF8.self))” has a name that is too long.")
        // A name of more than 100 bytes is cut in two at a slash. The one at the end of a folder's name belongs to the name
        let cut = path.count <= 100 ? nil : path.dropLast().indices.first { path[$0] == 0x2F && path.count - $0 - 1 <= 100 }
        guard path.count <= 100 || cut.map({ $0 <= 155 }) == true, link.utf8.count <= 100, size < 1 << 33 else { throw long }
        var header = Data(count: 512)
        func put(_ bytes: some Collection<UInt8>, _ at: Int) { header.replaceSubrange(at..<at + bytes.count, with: bytes) }
        func put(_ number: Int, _ at: Int, digits: Int) { put(String(format: "%0\(digits)lo", number).utf8, at) }
        put(path[(cut.map { $0 + 1 } ?? 0)...], 0)
        if let cut { put(path[..<cut], 345) }
        put(mode, 100, digits: 7)
        put(0, 108, digits: 7); put(0, 116, digits: 7)   // the numbers of root and wheel
        put(size, 124, digits: 11)
        put(1_767_225_600, 136, digits: 11)   // the start of 2026, always the same. The copies on the board get the date of the copying
        put(type.utf8, 156)
        put(link.utf8, 157)
        put("ustar\0".utf8, 257); put("00".utf8, 263)
        put("root".utf8, 265); put("wheel".utf8, 297)
        put(0, 329, digits: 7); put(0, 337, digits: 7)
        put(checksum(header), 148, digits: 6)
        header[155] = 0x20
        return header
    }

    /// Its own eight bytes count as spaces.
    private static func checksum(_ header: Data) -> Int { header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) } }

    // MARK: Checks

    /// Reads a package as the board will and compares every file with the list in it. Gives back the paths in the list; nothing is written.
    static func check(_ package: Data) throws -> [String] {
        let archive = try gunzip(package), damaged = Failure(what: "the archive is damaged.")
        var files: [String: Data] = [:], folders: Set<String> = [], links: Set<String> = [], at = 0
        while true {
            try Task.checkCancellation()
            guard at + 512 <= archive.count else { throw damaged }
            let header = archive.subdata(in: at..<at + 512)
            if header.allSatisfy({ $0 == 0 }) { break }
            func text(_ start: Int, _ length: Int) throws -> String {
                guard let text = String(bytes: header[start..<start + length].prefix { $0 != 0 }, encoding: .utf8) else { throw damaged }
                return text
            }
            func number(_ start: Int, _ length: Int) throws -> Int {
                guard let number = try Int(text(start, length).trimmingCharacters(in: .whitespaces), radix: 8), number >= 0 else { throw damaged }
                return number
            }
            guard try text(257, 6) == "ustar", try number(148, 8) == checksum(header) else { throw damaged }
            let prefix = try text(345, 155), name = try text(0, 100), size = try number(124, 12)
            var path = prefix.isEmpty ? name : "\(prefix)/\(name)"
            guard try number(108, 8) == 0, try number(116, 8) == 0, try text(265, 32) == "root", try text(297, 32) == "wheel" else { throw Failure(what: "“\(path)” doesn’t belong to the system.") }
            at += 512
            guard size <= archive.count - at else { throw damaged }
            if path.hasSuffix("/") { path.removeLast() }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false), parent = parts.dropLast().joined(separator: "/")
            // What is unpacked has to stay in its folder
            guard parts.first == "package", !parts.contains(where: { ["", ".", ".."].contains($0) || $0 == ".DS_Store" || $0.hasPrefix("._") }), parts.count == 1 || folders.contains(parent),
                  !folders.contains(path), !links.contains(path), files[path] == nil else { throw Failure(what: "“\(path)” isn’t allowed in it.") }
            switch header[156] {
            case UInt8(ascii: "5") where size == 0: folders.insert(path)
            case UInt8(ascii: "0"), 0: files[path] = archive.subdata(in: at..<at + size)
            case UInt8(ascii: "2") where size == 0:
                // So many folders deep lies the app or the bundle itself: package/files/Applications/<app>
                let bundle = path.hasPrefix("package/files/\(bundlePlace)/") ? 5 : path.hasPrefix("package/files/Applications/") ? 4 : Int.max, target = try text(157, 100)
                var depth = parts.count - 1
                guard depth >= bundle, !target.isEmpty, !target.hasPrefix("/") else { throw Failure(what: "“\(path)” leads out of its bundle.") }
                for part in target.split(separator: "/") {
                    depth += part == ".." ? -1 : part == "." ? 0 : 1
                    guard depth >= bundle else { throw Failure(what: "“\(path)” leads out of its bundle.") }
                }
                links.insert(path)
            default: throw Failure(what: "“\(path)” is of a kind that isn’t allowed in it.")
            }
            at += (size + 511) & ~511
        }
        guard let list = files.removeValue(forKey: "package/SUMS"), files.removeValue(forKey: "package/NAME") != nil, files.removeValue(forKey: "package/install.sh") != nil,
              files.removeValue(forKey: "package/FORMAT") == Data("\(formatNumber)\n".utf8), let places = files.removeValue(forKey: "package/PLACES"), !places.isEmpty else { throw Failure(what: "its list, its name, its places, its format or install.sh is missing.") }
        var listed: [String] = []
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") {
            try Task.checkCancellation()
            guard line.utf8.count > 68, line.dropFirst(64).hasPrefix("  ./") else { throw Failure(what: "its list can’t be read.") }
            let path = String(line.dropFirst(68))
            guard let data = files.removeValue(forKey: "package/files/\(path)"), hex(SHA256.hash(data: data)) == line.prefix(64) else { throw Failure(what: "“\(path)” isn’t as listed.") }
            listed.append(path)
        }
        guard !listed.isEmpty, files.isEmpty else { throw Failure(what: "“\(files.keys.min() ?? "")” isn’t in its list.") }
        return listed
    }

    /// Unpacks the package as the board does and runs install.sh on an empty system in a folder. A mistake there would cost three starts of the board before macOS goes on without the graphics chip.
    private func rehearse(_ package: Data) async throws {
        let manager = FileManager.default, folder = work.appending(path: ".setup-\(UUID().uuidString)"), root = folder.appending(path: "root"), file = folder.appending(path: "package.tgz")
        defer { try? manager.removeItem(at: folder) }
        // These come with macOS. install.sh must not make the first itself: Apple's has a protection
        for name in ["Library/GPUBundles", "Library/LaunchDaemons", "Library/Preferences", "Library/Application Support", "Applications", "usr/local"] { try manager.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true) }
        try package.write(to: file)
        try await run(["/usr/bin/tar", "-xzf", file.path, "-C", folder.path], or: "it can’t be unpacked.")
        try await run(["/bin/bash", folder.appending(path: "package/install.sh").path, folder.appending(path: "package").path, root.path], or: "install.sh doesn’t get along with these files.")
        for path in [Self.bundlePlace, "Applications/\(settingsApp.lastPathComponent)"] {
            guard Self.isSigned(root.appending(path: path)) else { throw Failure(what: "the signature of “\((path as NSString).lastPathComponent)” isn’t valid.") }
        }
        for (path, entry) in try commands.map(Self.read) ?? [:] {
            let copy = root.appending(path: path)
            guard case .file(let data, let isProgram) = entry, (try? Data(contentsOf: copy)) == data, manager.isExecutableFile(atPath: copy.path) == isProgram else { throw Failure(what: "install.sh doesn’t put “\(path)” into its place.") }
        }
    }

    private func run(_ arguments: [String], or message: String) async throws {
        // Only what the job has on the board: no other program may help out here
        do { try await Command(arguments: arguments, folder: work, environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], log: log).run() } catch is Command.Failure { throw Failure(what: message) }
    }

    static func isHardenedWithoutCertificate(_ bundle: URL) -> Bool {
        var code: SecStaticCode?, information: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code, SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let flags = (information as? [CFString: Any])?[kSecCodeInfoFlags] as? UInt32 else { return false }
        return SecCodeSignatureFlags(rawValue: flags).isSuperset(of: [.adhoc, .runtime])
    }

    /// Like codesign --verify --strict --deep.
    static func isSigned(_ bundle: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures), nil) == errSecSuccess
    }

    // MARK: gzip

    private static func gzip(_ data: Data) throws -> Data {
        try pump(data, limit: .max, start: { deflateInit2_($0, 6, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) }, step: { deflate($0, $1 ? Z_FINISH : Z_NO_FLUSH) }, end: { deflateEnd($0) })
    }

    private static func gunzip(_ data: Data) throws -> Data {
        // Nothing of ours comes near a gigabyte
        try pump(data, limit: 1 << 30, start: { inflateInit2_($0, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) }, step: { stream, _ in inflate(stream, Z_NO_FLUSH) }, end: { inflateEnd($0) })
    }

    private static func pump(_ input: Data, limit: Int, start: (z_streamp) -> Int32, step: (z_streamp, _ isLast: Bool) -> Int32, end: (z_streamp) -> Int32) throws -> Data {
        // zlib remembers where its state lies: it must not move
        let stream = z_streamp.allocate(capacity: 1), piece = 1 << 20, buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: piece), damaged = Failure(what: "the archive is damaged.")
        stream.initialize(to: z_stream())
        defer { stream.deallocate(); buffer.deallocate() }
        guard start(stream) == Z_OK else { throw Failure(what: "there isn’t enough memory.") }
        defer { _ = end(stream) }
        var output = Data(), at = 0
        try input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { throw damaged }
            while true {
                try Task.checkCancellation()
                let count = min(piece, bytes.count - at)
                (stream.pointee.next_in, stream.pointee.avail_in) = (UnsafeMutablePointer(mutating: base + at), uInt(count))
                (stream.pointee.next_out, stream.pointee.avail_out) = (buffer, uInt(piece))
                let status = step(stream, at + count == bytes.count)
                at += count - Int(stream.pointee.avail_in)
                output.append(buffer, count: piece - Int(stream.pointee.avail_out))
                guard output.count <= limit else { throw damaged }
                if status == Z_STREAM_END { break }
                guard status == Z_OK else { throw damaged }   // also if the end is missing
            }
        }
        guard at == input.count else { throw damaged }
        return output
    }
}

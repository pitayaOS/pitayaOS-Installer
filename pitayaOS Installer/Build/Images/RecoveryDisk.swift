import CryptoKit
import Foundation
import Security

/// Recovery's raw disk with what the board needs in it: the graphics driver's Metal bundle, two files with settings, and a link through which Apple's installer finds macOS on the drive.
/// No file of Apple's is changed or removed. The result fits every board and can be kept; it is not the same byte for byte twice.
nonisolated struct RecoveryDisk: Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// From `InstallerPackage`. It is only read.
    let appleDisk: URL
    /// Of the same build as the graphics driver in the kernel collection.
    let metalBundle: URL

    /// By another name the driver would not find it.
    static let bundleName = "BroadcomV3D71MTLDriver.bundle"
    private static let extensions = "System/Library/Extensions", preferences = "System/Library/Templates/Data/Library/Preferences"

    /// Makes it as a new file. If something is wrong with it, no file is left there.
    @concurrent func make(at output: URL, tools: DiskTools) async throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: output.path]) }
        guard metalBundle.lastPathComponent == Self.bundleName else { throw Failure(errorDescription: "The graphics driver’s bundle has to have the name “\(Self.bundleName)”.") }
        try Self.checkSignature(of: metalBundle)
        guard try APFSOwners(of: appleDisk).isUntouched else { throw Failure(errorDescription: "Recovery’s disk isn’t as Apple sealed it.") }
        let apple = try APFSOwners.files(on: appleDisk), additions = try Self.additions(bundle: metalBundle, installer: Self.installer(in: apple))
        guard let first = additions.keys.sorted().first(where: { apple[$0] != nil }) else {
            return try await make(at: output, apple: apple, additions: additions, tools: tools)
        }
        throw Failure(errorDescription: "Recovery already has “\(first)”.")
    }

    private func make(at output: URL, apple: [String: APFSOwners.File], additions: [String: Addition], tools: DiskTools) async throws {
        let manager = FileManager.default, unfinished = output.deletingLastPathComponent().appending(path: ".\(output.lastPathComponent)-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: unfinished) }
        // On the same drive this takes no time and no room. Of a link, only the link would be copied
        try manager.copyItem(at: appleDisk.resolvingSymlinksInPath(), to: unfinished)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unfinished.path)

        try await Self.withVolume(of: unfinished, readOnly: false, tools: tools) { try Self.add(additions, to: $0) }
        try APFSOwners.giveToRoot(in: unfinished)

        let state = try APFSOwners(of: unfinished), differences = try Self.differences(apple: apple, ours: APFSOwners.files(on: unfinished), additions: additions)
        guard differences.isEmpty else { throw Failure(errorDescription: "Recovery’s disk isn’t as it should be: \(differences.prefix(3).joined(separator: ", "))\(differences.count > 3 ? " and \(differences.count - 3) more" : "").") }
        // Also what has no name must not have become more. A disk whose seal isn't broken wouldn't have our files
        guard state.nobodys == 0, state.isSealBroken, try state.files == APFSOwners(of: appleDisk).files + additions.count else { throw Failure(errorDescription: "Recovery’s disk isn’t as it should be: it has files that nobody asked for.") }
        try await Self.withVolume(of: unfinished, readOnly: true, tools: tools) { volume in
            for (path, addition) in additions {
                try Task.checkCancellation()
                guard case .file(let data, _) = addition else { continue }
                guard try Data(contentsOf: volume.appending(path: path)) == data else { throw Failure(errorDescription: "“\(path)” wasn’t written correctly to Recovery’s disk.") }
            }
            try Self.checkSignature(of: volume.appending(path: "\(Self.extensions)/\(Self.bundleName)"))
        }
        try manager.moveItem(at: unfinished, to: output)
    }

    // MARK: What is added

    enum Addition: Sendable, Equatable {
        case folder, link(to: String), file(Data, isProgram: Bool)

        var mode: UInt16 {
            switch self {
            case .folder: 0o040755
            case .link: 0o120755
            case .file(_, let isProgram): isProgram ? 0o100755 : 0o100644
            }
        }
    }

    /// All that is new on the disk, by path, and nothing else is.
    static func additions(bundle: URL, installer: String) throws -> [String: Addition] {
        func settings(_ values: [String: Any]) throws -> Addition { .file(try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0), isProgram: false) }
        let support = "\(installer)/Contents/SharedSupport"
        var result: [String: Addition] = [
            "\(extensions)/\(bundleName)": .folder,
            // Recovery copies these three to where programs look for them. The first turns off the compression of pictures in memory
            "\(preferences)/.GlobalPreferences.plist": try settings(["CAEnableIOSurfaceCompression": false, "CAEnableFramebufferCompression": false]),
            // The installer is not to look for a newer iBoot than the one in its package
            "\(preferences)/com.apple.installassistant.plist": try settings(["IASkipSFRScan": true]),
            // The installer keeps the board awake, but not the display: after ten minutes it would be black, and stay so for half an hour
            "\(preferences)/com.apple.PowerManagement.plist": try settings(["AC Power": ["Display Sleep Timer": 0]]),
            // Without the link, or without the volume, the installer downloads the newest macOS, which our drivers don't fit
            support: .folder,
            "\(support)/\(InstallSource.packageName)": .link(to: InstallSource.linkTarget)
        ]
        for path in try FileManager.default.subpathsOfDirectory(atPath: bundle.path) {
            let url = bundle.appending(path: path), attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if url.lastPathComponent == ".DS_Store" { continue }
            result["\(extensions)/\(bundleName)/\(path)"] = switch attributes[.type] as? FileAttributeType {
            case .typeDirectory: .folder
            case .typeSymbolicLink: .link(to: try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
            case .typeRegular: .file(try Data(contentsOf: url), isProgram: ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 != 0)
            default: throw Failure(errorDescription: "The graphics driver’s bundle has something in it that isn’t a file: “\(path)”.")
            }
        }
        return result
    }

    /// Its name changes with each macOS, such as “Install macOS Tahoe.app”.
    static func installer(in files: [String: APFSOwners.File]) throws -> String {
        let names = files.keys.filter { $0.wholeMatch(of: /Install macOS [^\/]+\.app/) != nil }
        guard let name = names.first, names.count == 1 else { throw Failure(errorDescription: "Apple’s installer wasn’t found in Recovery.") }
        return name
    }

    private static func add(_ additions: [String: Addition], to volume: URL) throws {
        // A folder comes before what is in it. Nothing is copied together with its attributes, so no mark that it was downloaded comes along
        for (path, addition) in additions.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let place = volume.appending(path: path).path
            func check(_ result: Int32) throws { if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) } }
            switch addition {
            case .folder: try check(mkdir(place, 0o755))
            case .link(let target): try check(symlink(target, place))
            case .file(let data, _):
                let file = try PlacedFile(creating: URL(filePath: place))
                try file.write(data, at: 0)
            }
            // The rights that a new file gets depend on the user's settings
            try check(lchmod(place, mode_t(addition.mode & 0o7777)))
        }
        // macOS may leave these on every volume that it opens for writing
        for name in [".fseventsd", ".Trashes", ".DS_Store", ".Spotlight-V100", ".TemporaryItems"] where FileManager.default.fileExists(atPath: volume.appending(path: name).path) {
            try FileManager.default.removeItem(at: volume.appending(path: name))
        }
    }

    // MARK: Checks

    /// What isn't as wanted: Apple's files have to be there unchanged, and besides them exactly the additions, which belong to root.
    static func differences(apple: [String: APFSOwners.File], ours: [String: APFSOwners.File], additions: [String: Addition]) -> [String] {
        var result: [String] = []
        for (path, file) in apple where ours[path] != file { result.append("“\(path)” is \(ours[path] == nil ? "missing" : "changed")") }
        for (path, file) in ours where apple[path] == nil {
            guard let addition = additions[path] else { result.append("“\(path)” doesn’t belong there"); continue }
            var link: String?, size: UInt64 = 0
            switch addition {
            case .folder: break
            case .link(let target): link = target
            case .file(let data, _): size = UInt64(data.count)
            }
            // macOS marks every new file with the program that made it, and lets nobody take that off
            let attributes = Set(file.attributes.keys).subtracting(["com.apple.provenance", "com.apple.fs.symlink"])
            if file.mode != addition.mode || file.owner != 0 || file.group != 0 || file.flags != 0 || file.size != size || file.link != link || !attributes.isEmpty { result.append("“\(path)” is wrong") }
        }
        for path in additions.keys where ours[path] == nil { result.append("“\(path)” is missing") }
        return result.sorted()
    }

    /// The bundle is signed without anybody's certificate. This says only that nothing in it was changed or left out since.
    private static func checkSignature(of bundle: URL) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), nil) == errSecSuccess else {
            throw Failure(errorDescription: "The graphics driver’s bundle is incomplete or damaged: its signature isn’t right.")
        }
    }

    // MARK: The volume

    /// Opens the only volume of the disk for `work`, and closes it and the disk afterwards in every case.
    private static func withVolume(of disk: URL, readOnly: Bool, tools: DiskTools, _ work: (URL) async throws -> Void) async throws {
        try await AttachedImage.opened(disk, readOnly: readOnly, tools: tools) { image in
            let partition = image.partition(1), info = AttachedImage.plist(try await tools.read(["/usr/sbin/diskutil", "info", "-plist", partition], or: "Recovery’s disk can’t be read."))
            guard let container = info?["APFSContainerReference"] as? String else { throw Failure(errorDescription: "macOS found no volume on Recovery’s disk.") }
            let list = AttachedImage.plist(try await tools.read(["/usr/sbin/diskutil", "apfs", "list", "-plist", container], or: "Recovery’s disk can’t be read."))
            // Its numbers are the same on every copy. So make sure that this is the volume on our image and on no other
            guard let found = (list?["Containers"] as? [[String: Any]])?.first, found["DesignatedPhysicalStore"] as? String == partition, let volumes = found["Volumes"] as? [[String: Any]], volumes.count == 1,
                  let volume = volumes[0]["DeviceIdentifier"] as? String else { throw Failure(errorDescription: "macOS found no volume on Recovery’s disk.") }
            try await image.mounted(volume, readOnly: readOnly, work)
        }
    }
}

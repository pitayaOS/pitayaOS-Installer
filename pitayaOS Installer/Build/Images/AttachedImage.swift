import Foundation

/// A raw disk image that macOS sees as a drive for a while. Nobody has to be root for that: the drive belongs to who attached it.
/// Everything that makes an image gets its device from here and from nowhere else, so nothing of that can reach a real drive. Only DriveHold writes to one.
nonisolated struct AttachedImage: Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    let url: URL
    /// Such as disk9.
    let disk: String
    private let tools: DiskTools

    /// - Parameter owners: false lets a user write into folders that belong to root. What is new then belongs to nobody (99:99).
    static func attach(_ url: URL, readOnly: Bool, owners: Bool = false, tools: DiskTools) async throws -> AttachedImage {
        let data = try await tools.read(["/usr/bin/hdiutil", "attach", "-plist", "-nomount", "-nobrowse", "-noautoopen", "-owners", owners ? "on" : "off", "-imagekey", "diskimage-class=CRawDiskImage"]
            + (readOnly ? ["-readonly"] : []) + [url.path], or: "“\(url.lastPathComponent)” couldn’t be opened as a drive.")
        // They come in no order, and an APFS container in the image is a "whole drive" of its own
        let container = "EF57347C-0000-11AA-AA11-00306543ECAC"
        let disks = (plist(data)?["system-entities"] as? [[String: Any]] ?? []).filter { $0["content-hint"] as? String != container }
            .compactMap { ($0["dev-entry"] as? String)?.wholeMatch(of: /\/dev\/(disk[0-9]+)/).map { String($0.1) } }
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        for disk in disks {
            let info = (try? await tools.read(["/usr/sbin/diskutil", "info", "-plist", disk], or: "")).flatMap(plist) ?? [:]
            guard info["BusProtocol"] as? String == "Disk Image", info["WholeDisk"] as? Bool == true, info["VirtualOrPhysical"] as? String != "Virtual" || info["APFSContainerReference"] == nil,
                  size != nil, (info["TotalSize"] as? NSNumber ?? info["Size"] as? NSNumber) == size else { continue }
            return AttachedImage(url: url, disk: disk, tools: tools)
        }
        // Nothing of ours stays attached
        if let disk = disks.first { try? await tools.detach(disk) }
        try Task.checkCancellation()
        throw Failure(errorDescription: "“\(url.lastPathComponent)” couldn’t be opened as a drive.")
    }

    /// Such as disk9s4. The first partition has the number 1.
    func partition(_ number: Int) -> String { "\(disk)s\(number)" }

    /// Runs `work` while the volume is mounted at a folder that is only for that. `device` has to be on this image, or in a container that lies on it.
    func mounted<Result>(_ device: String, readOnly: Bool = false, _ work: (URL) async throws -> Result) async throws -> Result {
        let folder = URL(filePath: "/private/tmp/pitayaOS-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { rmdir(folder.path) }
        try await tools.run(["/usr/sbin/diskutil", "mount"] + (readOnly ? ["readOnly"] : []) + ["nobrowse", "-mountPoint", folder.path, device], tries: 3, or: "The volume \(device) couldn’t be opened.")
        let result: Result
        do { result = try await work(folder) } catch {
            try? await tools.unmount(folder)
            throw error
        }
        try await tools.unmount(folder)
        return result
    }

    /// Has to come at the end in every case. It also works after the build was cancelled.
    func detach() async throws { try await tools.detach(disk) }

    /// What an earlier build left open because the app was ended in the middle: images below the app's own folder, and the empty folders that their volumes had. Nothing of the user's lies there.
    static func closeLeftovers(below folder: URL, tools: DiskTools) async {
        let own = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/", info = (try? await tools.read(["/usr/bin/hdiutil", "info", "-plist"], or: "")).flatMap(plist)
        for image in info?["images"] as? [[String: Any]] ?? [] {
            guard let path = image["image-path"] as? String, URL(filePath: path).resolvingSymlinksInPath().path.hasPrefix(own),
                  let device = (image["system-entities"] as? [[String: Any]])?.compactMap({ $0["dev-entry"] as? String }).first else { continue }
            try? await tools.run(["/usr/bin/hdiutil", "detach", "-force", device], tries: 3, or: "")
        }
        // rmdir takes only empty ones, and none that is in use
        for name in (try? FileManager.default.contentsOfDirectory(atPath: "/private/tmp")) ?? [] where name.wholeMatch(of: /pitayaOS-[0-9A-F]{8}/) != nil { rmdir("/private/tmp/\(name)") }
    }

    static func plist(_ data: Data) -> [String: Any]? { (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] }
}

/// macOS's programs for drives, each with some patience: they are often busy for a moment.
nonisolated struct DiskTools: Sendable {
    let environment: [String: String]
    let log: URL

    init(environment: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8"], log: URL) { (self.environment, self.log) = (environment, log) }

    private func command(_ arguments: [String]) -> Command { Command(arguments: arguments, folder: URL(filePath: "/"), environment: environment, log: log) }

    func run(_ arguments: [String], tries: Int = 1, or message: String) async throws {
        for attempt in 1...max(tries, 1) {
            do { return try await command(arguments).run() } catch is Command.Failure {
                if attempt < tries { try await Task.sleep(for: .seconds(3)) }
            }
        }
        throw AttachedImage.Failure(errorDescription: message)
    }

    /// One line of ours in the log. Without a log nothing is lost but the line.
    func note(_ line: String) {
        guard let file = try? FileHandle(forWritingTo: log) else { return }
        defer { try? file.close() }
        _ = try? file.seekToEnd()
        try? file.write(contentsOf: Data("\(line)\n".utf8))
    }

    func read(_ arguments: [String], or message: String) async throws -> Data {
        do { return try await command(arguments).read() } catch is Command.Failure { throw AttachedImage.Failure(errorDescription: message) }
    }

    /// These two go on to their end also if the build is cancelled: what is attached must not stay.
    fileprivate func unmount(_ folder: URL) async throws { try await toTheEnd { try await run(["/usr/sbin/diskutil", "unmount", folder.path], tries: 8, or: "A volume of the image couldn’t be closed.") } }
    fileprivate func detach(_ disk: String) async throws { try await toTheEnd { try await run(["/usr/bin/hdiutil", "detach", "/dev/\(disk)"], tries: 10, or: "The drive of the image couldn’t be closed.") } }

    private func toTheEnd(_ work: @escaping @Sendable () async throws -> Void) async throws { try await Task.detached { try await work() }.value }
}

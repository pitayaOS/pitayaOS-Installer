import Foundation

/// Reads from an "Install macOS" app which build it installs. That is only written on the disk image inside of it.
/// An actor: an image can be attached once at a time, and one search may follow another quickly.
actor InstallerBuilds {
    static let shared = InstallerBuilds()

    private struct Key: Hashable {
        let url: URL
        let changed: Date?
    }

    private var known: [Key: (version: String, build: String)] = [:]

    /// The component with its version and build, or as it was if they can't be read.
    func complete(_ component: Component) -> Component {
        guard component.kind == .macOS, component.build == nil, component.url.pathExtension == "app" else { return component }
        let image = component.url.appending(path: "Contents/SharedSupport/SharedSupport.dmg")
        let key = Key(url: component.url, changed: try? image.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        guard let release = known[key] ?? read(image) else { return component }
        known[key] = release
        var component = component
        (component.version, component.build, component.macOSVersion) = (release.version, release.build, release.version)
        return component
    }

    private func read(_ image: URL) -> (version: String, build: String)? {
        // Apple's installer keeps it attached while it is open
        if let folder = Self.mountPoint(of: image) { return Self.release(in: folder) }
        let folder = URL.temporaryDirectory.appending(path: "installer-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        guard Tool.run("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--mountOptions", "nobrowse", "--mountPoint", folder.path, image.path]) != nil else { return nil }
        defer { _ = Tool.run("/usr/sbin/diskutil", ["eject", folder.path]) }
        return Self.release(in: folder)
    }

    private static func mountPoint(of image: URL) -> URL? {
        guard let data = Tool.run("/usr/bin/hdiutil", ["info", "-plist"]),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let attached = (info["images"] as? [[String: Any]])?.first(where: { $0["image-path"] as? String == image.path }) else { return nil }
        return (attached["system-entities"] as? [[String: Any]])?.compactMap { $0["mount-point"] as? String }.first.map { URL(filePath: $0) }
    }

    private static func release(in folder: URL) -> (version: String, build: String)? {
        let name = "com_apple_MobileAsset_MacSoftwareUpdate"
        guard let data = try? Data(contentsOf: folder.appending(path: "\(name)/\(name).xml")),
              let catalogue = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let asset = (catalogue["Assets"] as? [[String: Any]])?.first,
              let version = asset["OSVersion"] as? String, let build = asset["Build"] as? String else { return nil }
        return (version, build)
    }
}

nonisolated enum Tool {
    /// Runs a program and waits for it. Its output, or nil if it failed.
    static func run(_ path: String, _ arguments: [String]) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? output : nil
    }
}

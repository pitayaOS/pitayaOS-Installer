import Foundation

/// Finds the components in their usual places, and says what a file is that the user chose.
nonisolated enum ComponentFinder {
    @concurrent static func findAll(_ needs: BuildNeeds) async -> [Component] {
        var all: [Component] = []
        for component in needs.kinds.flatMap({ find($0, needs) }) { all.append(await InstallerBuilds.shared.complete(component)) }
        return all
    }

    /// What this file is, with all that can be read from it.
    @concurrent static func identify(_ url: URL, as kind: ComponentKind, _ needs: BuildNeeds) async -> Component? {
        guard let component = inspect(url, as: kind, needs) else { return nil }
        return await InstallerBuilds.shared.complete(component)
    }

    static func find(_ kind: ComponentKind, _ needs: BuildNeeds) -> [Component] {
        switch kind {
        case .xcode:
            // The selected one first
            let selected = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")
            var seen = Set<URL>()
            return [selected, "/Applications/Xcode.app"].compactMap(\.self).compactMap { inspect(URL(filePath: $0), as: kind, needs) }.filter { seen.insert($0.url).inserted }
        case .kernelDebugKit:
            return contents(of: "/Library/Developer/KDKs").compactMap { inspect($0, as: kind, needs) }.sorted(by: isNewer)
        case .macOS:
            return contents(of: "/Applications").compactMap { inspect($0, as: kind, needs) }.sorted(by: isNewer)
        case .metalToolchain:
            let toolchain = contents(of: "/System/Library/AssetsV2/com_apple_MobileAsset_MetalToolchain").first { $0.pathExtension == "asset" }
            return toolchain.map { [Component(kind: kind, url: $0, name: "Installed")] } ?? []
        case .homebrewTools:
            // The scripts of the graphics driver expect Homebrew in this place
            let folder = URL(filePath: "/opt/homebrew/opt")
            return needs.homebrewPackages.allSatisfy { exists(folder, $0) } ? [Component(kind: kind, url: folder, name: "Installed")] : []
        case .rust:
            let places = ["/opt/homebrew/bin/rustup", NSHomeDirectory() + "/.cargo/bin/rustup"].map { URL(filePath: $0) }
            return places.first { FileManager.default.fileExists(atPath: $0.path) }.map { [Component(kind: kind, url: $0, name: "Installed")] } ?? []
        case .radioFirmware:
            // What the app has downloaded or was given before
            return [inspect(RadioFirmware(needs: needs).folder, as: kind, needs)].compactMap(\.self)
        }
    }

    static func inspect(_ url: URL, as kind: ComponentKind, _ needs: BuildNeeds) -> Component? {
        switch kind {
        case .xcode: xcode(at: url)
        case .kernelDebugKit: kernelDebugKit(at: url)
        case .macOS: installerApp(at: url)
        case .radioFirmware: !needs.firmwareFiles.isEmpty && needs.firmwareFiles.allSatisfy { exists(url, $0) } ? Component(kind: kind, url: url, name: url.lastPathComponent) : nil
        case .metalToolchain, .homebrewTools, .rust: nil
        }
    }

    private static func xcode(at url: URL) -> Component? {
        var url = url.standardizedFileURL
        // xcode-select names the folder inside of the app
        if url.path.hasSuffix(".app/Contents/Developer") { url = url.deletingLastPathComponent().deletingLastPathComponent() }
        url = URL(filePath: url.path)
        guard exists(url, "Contents/Developer/usr/bin/xcodebuild") else { return nil }
        let version = plist(url.appending(path: "Contents/version.plist"))
        return Component(kind: .xcode, url: url, name: "Xcode", version: version["CFBundleShortVersionString"] as? String, build: version["ProductBuildVersion"] as? String)
    }

    private static func kernelDebugKit(at url: URL) -> Component? {
        guard url.pathExtension == "kdk", exists(url, "System/Library/Extensions") else { return nil }
        let names = url.lastPathComponent.wholeMatch(of: /KDK_([0-9.]+)_([0-9A-Za-z]+)\.kdk/)
        return Component(kind: .kernelDebugKit, url: url, name: "KDK", version: names.map { String($0.1) }, build: names.map { String($0.2) },
                         macOSVersion: names.map { String($0.1) })
    }

    private static func installerApp(at url: URL) -> Component? {
        guard url.pathExtension == "app", exists(url, "Contents/SharedSupport/SharedSupport.dmg") else { return nil }
        let info = plist(url.appending(path: "Contents/Info.plist"))
        guard (info["CFBundleIdentifier"] as? String)?.hasPrefix("com.apple.InstallAssistant.") == true else { return nil }
        let name = info["CFBundleDisplayName"] as? String ?? url.deletingPathExtension().lastPathComponent
        // Which build it installs, `InstallerBuilds` finds out
        return Component(kind: .macOS, url: url, name: name.replacingOccurrences(of: "Install ", with: ""),
                         macOSVersion: info["DTPlatformVersion"] as? String)
    }

    static func isNewer(_ a: Component, _ b: Component) -> Bool {
        (a.macOSVersion ?? "").compare(b.macOSVersion ?? "", options: .numeric) == .orderedDescending
    }

    private static func contents(of folder: String) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: nil)) ?? []
    }

    private static func exists(_ url: URL, _ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appending(path: path).path)
    }

    private static func plist(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }
}

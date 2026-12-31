import AppKit

/// A macOS that Apple offers as an installer app.
nonisolated struct MacOSRelease: Identifiable, Hashable, Sendable {
    let name: String
    let version: String
    let build: String
    let bytes: Int64

    var id: String { build }

    /// The releases with these major versions, newest first. Nil if Apple's server doesn't answer.
    @concurrent static func available(_ majors: Set<String>) async -> [MacOSRelease]? {
        Tool.run("/usr/sbin/softwareupdate", ["--list-full-installers"]).map { parse(String(decoding: $0, as: UTF8.self), majors) }
    }

    static func parse(_ list: String, _ majors: Set<String>) -> [MacOSRelease] {
        list.matches(of: /Title: (.+?), Version: ([0-9.]+), Size: ([0-9]+)KiB, Build: ([0-9A-Za-z]+)/).map {
            MacOSRelease(name: String($0.1), version: String($0.2), build: String($0.4), bytes: (Int64($0.3) ?? 0) * 1024)
        }
        .filter { majors.contains($0.version.majorVersion) }
        .sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }
}

/// How to get a component that is missing.
nonisolated struct InstallGuide: Hashable, Sendable {
    enum Action: Hashable, Sendable {
        /// Runs in Terminal, where the user sees what happens, and where a password goes to macOS and not to this app.
        case terminal(String)
        case open(URL, title: String)
    }

    var steps: [String]
    var action: Action?

    static func guide(for kind: ComponentKind, xcode: Component?, macOS: Component?, release: MacOSRelease?, needs: BuildNeeds, hasHomebrew: Bool) -> InstallGuide {
        switch kind {
        case .xcode:
            return InstallGuide(steps: ["Install Xcode from the App Store.", "Open it once, and let it install what it asks for."],
                                action: .open(URL(string: "macappstore://apps.apple.com/app/id497799835")!, title: "Open App Store"))
        case .metalToolchain:
            guard let xcode else { return InstallGuide(steps: ["Install Xcode first. The Metal toolchain is a part of it that is downloaded separately."]) }
            return InstallGuide(steps: ["Xcode downloads it in Terminal, about 900 MB.", "Come back here when it’s done."],
                                action: .terminal("DEVELOPER_DIR=\(quoted(xcode.url.path + "/Contents/Developer")) xcodebuild -downloadComponent MetalToolchain"))
        case .kernelDebugKit:
            let version = macOS?.version.map { " " + $0 } ?? "", build = macOS?.build.map { " build " + $0 } ?? ""
            var page = URLComponents(string: "https://developer.apple.com/download/all/")!
            page.queryItems = [URLQueryItem(name: "q", value: "Kernel Debug Kit" + version)]
            return InstallGuide(steps: [
                "Sign in to Apple’s developer website. Only you can do that, so the app can’t download the kit itself.",
                macOS?.build == nil ? "Download the Kernel Debug Kit for exactly the build of your macOS." : "Download “Kernel Debug Kit\(version)\(build)”.",
                "Open the disk image, and then the package in it.",
            ], action: .open(page.url!, title: "Open Website"))
        case .macOS:
            guard let release else { return InstallGuide(steps: []) }
            return InstallGuide(steps: [
                "Apple’s software update downloads \(release.bytes.formatted(.byteCount(style: .file))) in Terminal, and asks for your password.",
                "The installer app appears in Applications. It may replace an older one of the same name.",
            ], action: .terminal("sudo softwareupdate --fetch-full-installer --full-installer-version \(release.version)"))
        case .homebrewTools, .rust:
            guard hasHomebrew else {
                return InstallGuide(steps: ["Install Homebrew first, as its website says.", "Come back here for the rest."],
                                    action: .open(URL(string: "https://brew.sh")!, title: "Open Website"))
            }
            let formulas = kind == .rust ? ["rustup"] : needs.homebrewPackages
            return InstallGuide(steps: ["Homebrew installs \(formulas.formatted()) in Terminal.", "Come back here when it’s done."],
                                action: .terminal("/opt/homebrew/bin/brew install " + formulas.joined(separator: " ")))
        case .radioFirmware:
            // RadioFirmwareSheet has its own words
            return InstallGuide(steps: [])
        }
    }

    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The file that Terminal runs.
    static func script(_ command: String) -> String {
        """
        #!/bin/zsh
        rm -f -- "$0"
        print -r -- \(quoted("pitayaOS Installer runs this command:\n\n    \(command)\n"))
        if \(command); then
            print "\\nDone. You can close this window and go back to pitayaOS Installer."
        else
            print "\\nThat didn’t work. The reason is above."
        fi

        """
    }

    @MainActor static func openTerminal(_ command: String) -> Bool {
        let file = URL.temporaryDirectory.appending(path: "pitayaOS Installer \(UUID().uuidString.prefix(8)).command")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(script(command).utf8), attributes: [.posixPermissions: 0o700]),
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return false }
        NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}

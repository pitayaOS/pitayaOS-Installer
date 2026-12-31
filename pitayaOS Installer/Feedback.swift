import Foundation

/// A new issue on GitHub, filled in with what helps to find a fault. The app sends nothing: it opens a page in the browser, and people see all of it before they send it, or don't.
nonisolated struct Feedback: Sendable {
    /// Where the app's sources and its issues are.
    static let repository = "pitayaOS/pitayaOS-Installer"
    static var issues: URL { URL(string: "https://github.com/\(repository)/issues")! }
    /// The steps, and what is needed.
    static let help = URL(string: "https://github.com/\(repository)#readme")!
    static var license: URL { URL(string: "https://github.com/\(repository)/blob/main/LICENSE")! }

    /// The forms in .github/ISSUE_TEMPLATE, by their names.
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case failed = "installation-failed", board = "works-badly", idea
        var id: Self { self }
        var title: String {
            switch self {
            case .failed: "Creating the installer or installing macOS failed"
            case .board: "Something works badly on my Raspberry Pi"
            case .idea: "I have an idea"
            }
        }
    }

    /// What stands in the form already, by the names of its fields.
    var app = "", lists = "", mac = "", board = "", step = "", error = ""

    var rows: [(String, String)] { [("App", app), ("Lists", lists), ("Mac", mac), ("Board", board), ("Step", step), ("Error", error)].filter { !$0.1.isEmpty } }

    /// GitHub refuses an address of more than some 8,000 letters.
    private static let mostInError = 1500

    func address(_ kind: Kind) -> URL {
        var parts = URLComponents(string: "https://github.com/\(Self.repository)/issues/new")!
        var fields = [("template", "\(kind.rawValue).yml"), ("app", app), ("lists", lists)]
        if kind != .idea { fields += [("mac", mac), ("board", board), ("step", step), ("error", error.count > Self.mostInError ? "…" + error.suffix(Self.mostInError) : error)] }
        parts.queryItems = fields.filter { !$0.1.isEmpty }.map { URLQueryItem(name: $0.0, value: $0.1) }
        // A plus sign would arrive as a space
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    /// "Mac16,1, macOS 26.7.5 (25G450)". No name and no number of this one Mac.
    static var thisMac: String {
        func value(_ name: String) -> String {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
            var text = [CChar](repeating: 0, count: size)
            return sysctlbyname(name, &text, &size, nil, 0) == 0 ? String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) : ""
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(value("hw.model")), macOS \(version.majorVersion).\(version.minorVersion)\(version.patchVersion == 0 ? "" : ".\(version.patchVersion)") (\(value("kern.osversion")))"
    }

    static var thisApp: String { "pitayaOS Installer \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")" }
}

/// Takes out of a text what says who somebody is, where they are, or which one of many devices they have.
nonisolated struct Cleaner: Sendable {
    /// Names that only this Mac knows: of the user, the computer, drives, networks.
    private let names: [String]

    init(names: [String]) {
        let user = NSFullUserName()
        let all = names + [NSUserName(), user] + user.split(separator: " ").map(String.init) + [ProcessInfo.processInfo.hostName, String(ProcessInfo.processInfo.hostName.prefix { $0 != "." }), Host.current().localizedName ?? ""]
        // Two letters stand in too many words. The longest first, so that no half of one stays
        self.names = Set(all.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count > 2 && !["localhost", "pitayaOS", "Macintosh HD", "Raspberry Pi"].contains($0) }).sorted { ($0.count, $0) > ($1.count, $1) }
    }

    func clean(_ text: String) -> String {
        var text = text
        // The app's own folder first: which file in it was meant helps, and it says nothing about anybody
        text.replace(/\/(?:Users|home)\/[^\/\n]+\/Library\/Caches\/io\.xcr\.pitayaOS-Installer[^\/\s]*/, with: "<work folder>")
        text.replace(/\/(?:Users|home)\/[^\/\n"“”'’:;,<>]+(?:\/[^\n"“”'’:;,<>]*)?/, with: "<folder of the user>")
        text.replace(/~\/[^\n"“”'’:;,<>]+/, with: "<folder of the user>")
        text.replace(/\/Volumes\/[^\n"“”'’:;,<>]+/, with: "<a volume>")
        text.replace(/\/(?:private\/)?var\/folders\/[^\n"“”'’:;,<>\s]+/, with: "<temporary folder>")
        for name in names { text = text.replacingOccurrences(of: "(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: name))(?![\\p{L}\\p{N}])", with: "<name>", options: [.regularExpression, .caseInsensitive]) }
        text.replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/, with: "<address>")
        text.replace(/\b(?:[0-9A-Fa-f]{1,2}[:-]){5}[0-9A-Fa-f]{1,2}\b/, with: "<address>")
        text.replace(/\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b/, with: "<address>")
        text.replace(/\b[0-9A-Fa-f]{1,4}(?:::?[0-9A-Fa-f]{1,4}){3,7}\b|\bf[de][0-9A-Fa-f]{2}:[0-9A-Fa-f:]+/, with: "<address>")
        text.replace(/\b[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\b/, with: "<number>")
        // A Raspberry Pi's serial number has 16 digits of this kind, a chip's ECID as well. A commit has 40, and stays
        text.replace(/\b(?:0x)?[0-9A-Fa-f]{16}\b/, with: "<number>")
        // Serial numbers of Macs and drives: capital letters and digits mixed
        text.replace(/\b(?!BCM[0-9])(?=[A-Z0-9]*[0-9])(?=[A-Z0-9]*[A-Z])[A-Z0-9]{9,20}\b/, with: "<number>")
        return text
    }

    /// The end of a log, cleaned, as a new file with a name that says what it is.
    func copy(of log: URL, into folder: URL) throws -> URL {
        let most = 2 << 20, handle = try FileHandle(forReadingFrom: log); defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > UInt64(most) ? size - UInt64(most) : 0)
        var text = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        // Half a line could hide the beginning of a name
        if size > UInt64(most) { text = "…\n" + text.drop { $0 != "\n" }.dropFirst() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = folder.appending(path: "pitayaOS Installer log, \(log.deletingPathExtension().lastPathComponent).txt")
        try Data(clean(text).utf8).write(to: copy, options: .atomic)
        return copy
    }
}

extension InstallerModel {
    /// What may stand in a new issue.
    var feedback: Feedback {
        var stage = step.rawValue, message = ""
        if case .failed(let text, _) = outcome, step == .finished { (stage, message) = ("Build: \(progress.stage)", text) } else if step == .building { stage = "Build: \(progress.stage)" } else if let distributionProblem { message = distributionProblem }
        let cleaner = Cleaner(names: privateNames), chosen = (step == .finished || step == .building ? plan?.board : board)
        let options = chosen.map { board in board.options.map { "\($0.id)=\($0.value(in: optionValues, of: board).word)" }.joined(separator: " ") } ?? ""
        return Feedback(app: Feedback.thisApp, lists: cleaner.clean(distribution.map(\.about) ?? "none"), mac: Feedback.thisMac, board: chosen.map { cleaner.clean("\($0.name) (\(options))") } ?? "", step: cleaner.clean(stage), error: cleaner.clean(message))
    }

    /// Everything that the app has heard of this Mac, its drives and the settings for the new macOS.
    private var privateNames: [String] {
        let drives = monitor.drives + [{ if case .drive(let drive) = plan?.destination { drive } else { nil } }()].compactMap(\.self), settings = [firstSettings] + [plan?.firstSettings].compactMap(\.self)
        return drives.flatMap { ($0.isInBoard ? [] : [$0.name]) + $0.volumes + $0.macOS } + settings.flatMap { [$0.computerName, $0.hostName, $0.wifiName, $0.wifiPassword, $0.publicKey] } + [listsFolder?.lastPathComponent, images.folder.lastPathComponent].compactMap(\.self).filter { $0 != "Downloads" }
    }

    /// The log of a build that failed.
    var failedLog: URL? { if case .failed(_, let log) = outcome, step == .finished { log } else { nil } }

    /// A copy of it that people can attach. Nil: it couldn't be made.
    func cleanedLog() -> URL? { failedLog.flatMap { try? Cleaner(names: privateNames).copy(of: $0, into: WorkFolder.standard.root.appending(path: "Feedback")) } }
}

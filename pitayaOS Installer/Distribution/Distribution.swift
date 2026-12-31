import Foundation

/// What belongs together: boards, their options, the versions of macOS and the projects with their commits. Everything the app offers comes from here.
nonisolated struct Distribution: Sendable {
    let name: String
    /// The number of the release, such as 0.1.
    let release: String
    let isDraft: Bool
    let boards: [Board]
    /// One list for each supported macOS, newest first.
    let macOS: [MacOSFile]
    /// Folders on this Mac that stand in for projects: local.json, which is never published.
    let localFolders: [String: URL]
    /// All as it is written, to be compared with others.
    let sum: ListsSum
    fileprivate let boardsByBuild: [String: [Board]]
    var origin = Origin.app(reason: nil)

    /// Where the lists come from.
    enum Origin: Hashable, Sendable {
        /// Built in. The reason says why they aren't from GitHub, if they should be.
        case app(reason: String?)
        case web(PublishedLists.Version)
        /// From GitHub on an earlier day, with the reason why not today.
        case kept(PublishedLists.Version, reason: String)
        case folder(URL)

        /// Whether they are a signed release from GitHub, of today or of an earlier day.
        var published: PublishedLists.Version? {
            switch self {
            case .web(let version), .kept(let version, _): version
            case .app, .folder: nil
            }
        }
    }

    /// "0.9" is older than "0.10".
    static func isOlder(_ release: String, than other: String) -> Bool { release.compare(other, options: .numeric) == .orderedAscending }

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// The copy that the app brings along.
    static var bundled: URL { Bundle.main.resourceURL! }

    static func load(from folder: URL) throws -> Distribution {
        let sum = ListsSum(folder)
        if let problem = sum.wrong.first { throw Problem(problem) }
        let release: ReleaseFile = try read(sum.release, "release.json")

        let lists = try release.macOS.map { entry -> MacOSFile in
            let list: MacOSFile = try read(sum.macOS[entry.build] ?? .null, entry.file)
            guard list.build == entry.build else { throw Problem("\(entry.file) is for build \(list.build), not \(entry.build).") }
            try list.projects.forEach(check)
            return list
        }.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
        var boards: [String: [Board]] = [:]
        for list in lists {
            let built = Set(list.projects.flatMap(\.builds))
            boards[list.build] = try release.boards.map { entry -> Board in
                guard let own = sum.sums.first(where: { $0.board == entry.id && $0.build == list.build }) else { return Board(entry: entry, file: nil, build: list.build) }
                for part in own.parts.sorted() where !built.contains(part) { throw Problem("\(entry.name) needs “\(part)”, which nothing builds for macOS \(list.version).") }
                return Board(entry: entry, file: try read(own.total, entry.file ?? ""), build: list.build)
            }
        }
        // Each with the newest macOS that it goes with
        let shown = release.boards.compactMap { entry in lists.lazy.compactMap { list in boards[list.build]?.first { $0.id == entry.id && $0.builds.contains(list.build) } }.first ?? boards.values.first?.first { $0.id == entry.id } }
        return Distribution(name: release.name, release: release.release, isDraft: release.status == "draft", boards: shown, macOS: lists, localFolders: try readLocalFolders(in: folder), sum: sum, boardsByBuild: boards)
    }

    /// A board as it is with this macOS: its parts and options can be others than with the next one.
    func board(_ id: Board.ID?, with build: String?) -> Board? {
        guard let build else { return boards.first { $0.id == id } }
        return boardsByBuild[build]?.first { $0.id == id }
    }

    /// The list for this macOS, or the one for the closest release with the same major version. With a board, only among those that it goes with.
    func list(for macOS: Component?, on board: Board? = nil) -> (list: MacOSFile, isExact: Bool)? {
        let lists = self.macOS.filter { board?.builds.contains($0.build) ?? true }
        if let exact = lists.first(where: { $0.build == macOS?.build }) { return (exact, true) }
        guard let version = macOS?.macOSVersion else { return lists.first.map { ($0, false) } }
        // The closest one that isn't newer, else the oldest
        let same = lists.filter { $0.version.split(separator: ".").first == version.split(separator: ".").first }
        return (same.first { $0.version.compare(version, options: .numeric) != .orderedDescending } ?? same.last).map { ($0, false) }
    }

    /// These go to git and into the names of folders.
    private static func check(_ project: MacOSFile.Project) throws {
        guard project.name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]*/) != nil else { throw Problem("“\(project.name)” can’t be the name of a project.") }
        if let url = project.url, url.wholeMatch(of: /https:\/\/[A-Za-z0-9.-]+\/[A-Za-z0-9._\/-]+/) == nil { throw Problem("\(project.name): “\(url)” isn’t the address of a repository.") }
        if let commit = project.commit, commit.wholeMatch(of: /[0-9a-f]{40}/) == nil { throw Problem("\(project.name): “\(commit)” isn’t a whole commit.") }
        for patch in project.patches ?? [] where !isInside(patch.file) || patch.sha256.wholeMatch(of: /[0-9a-f]{64}/) == nil { throw Problem("\(project.name): the change “\(patch.file)” isn’t described rightly.") }
        for path in (project.products ?? [:]).values where !isInside(path) { throw Problem("\(project.name): “\(path)” is outside of the project.") }
    }

    static func isInside(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~") && !path.split(separator: "/").contains("..")
    }

    private static func read<File: Decodable>(_ json: JSON, _ path: String) throws -> File {
        do {
            return try json.read()
        } catch let error as DecodingError {
            throw Problem("\(path): \(describe(error))")
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        func place(_ context: DecodingError.Context) -> String { context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: " → ") }
        return switch error {
        case .keyNotFound(let key, let context): "“\(key.stringValue)” is missing in \(place(context))."
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): "\(place(context)): \(context.debugDescription)"
        @unknown default: error.localizedDescription
        }
    }

    private static func readLocalFolders(in folder: URL) throws -> [String: URL] {
        struct LocalFile: Decodable { let projects: [String: String] }
        guard FileManager.default.fileExists(atPath: folder.appending(path: "local.json").path) else { return [:] }
        guard let file = try? JSONDecoder().decode(LocalFile.self, from: Data(contentsOf: folder.appending(path: "local.json"))) else { throw Problem("local.json can’t be read.") }
        return file.projects.mapValues { path in
            URL(filePath: (path as NSString).expandingTildeInPath, relativeTo: folder.appending(path: "", directoryHint: .isDirectory)).standardizedFileURL
        }
    }
}

nonisolated extension Distribution {
    /// "0.1 (draft)"
    var title: String { release + (isDraft ? " (draft)" : "") }

    /// Where the lists come from, in a few words.
    var place: String {
        switch origin {
        case .app: "Built into this app"
        case .web(let version), .kept(let version, _): "From GitHub, \(version.text)"
        case .folder(let folder): "From the folder “\(folder.lastPathComponent)”"
        }
    }

    /// The release and where its lists come from, in a sentence.
    var about: String {
        switch origin {
        case .app(let reason?): "Release \(title), built into this app. \(reason)"
        case .web(let version): "Release \(title), signed on \(version.date). From GitHub (\(version.commit.prefix(8)))."
        case .kept(let version, let reason): "Release \(title), signed on \(version.date), as this Mac kept it. \(reason)"
        case .app, .folder: "Release \(title). \(place)."
        }
    }
}

nonisolated extension Distribution.Origin {
    /// For the record on the drive. The folder's path is nobody's business.
    var lists: Installation.Lists {
        switch self {
        case .app: .init(from: "app")
        case .web(let version), .kept(let version, _): .init(from: "GitHub", tag: version.tag, commit: version.commit.isEmpty ? nil : version.commit)
        case .folder: .init(from: "folder")
        }
    }
}

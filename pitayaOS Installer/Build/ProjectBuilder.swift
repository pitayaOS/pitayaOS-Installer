import CryptoKit
import Foundation

/// Fetches one project and builds it.
nonisolated struct ProjectBuilder: Sendable {
    let item: BuildPlan.Project
    let work: WorkFolder
    let environment: [String: String]

    struct Failure: LocalizedError {
        let project: String
        let what: String
        let log: URL?
        var errorDescription: String? { "\(project): \(what)" }
    }

    private var project: MacOSFile.Project { item.project }
    private var folder: URL { work.source(of: project.name) }
    private var log: URL { work.log(of: project.name) }

    func prepareLog() throws { try Data().write(to: log) }

    // MARK: Sources

    func fetch() async throws {
        switch item.source {
        case .release:
            guard let commit = project.commit else { throw failure("It isn’t published yet. Choose a folder on this Mac for it, under Components, “Versions…”.") }
            try await fetch(commit, isCommit: true)
            try await change()
        case .version(let version):
            // A typed commit has to be one of the project's own as well. git also takes capital letters
            let isCommit = version.wholeMatch(of: /[0-9a-fA-F]{40}/) != nil
            if isCommit { try await checkThatItIsOurs(version.lowercased(), project.url ?? "", onAnyBranch: true) }
            try await fetch(isCommit ? version.lowercased() : version, isCommit: false)
        case .folder(let path): try await copy(URL(filePath: path))
        case .built: break
        }
    }

    /// What is ignored by git, such as the results of an earlier build, stays for the same version: so the next build is quick. Another version starts anew:
    /// some projects refuse results of other sources, and others would use them without a word.
    private func fetch(_ version: String, isCommit: Bool) async throws {
        guard let url = project.url else { throw failure("It isn’t published yet. Choose a folder on this Mac for it, under Components, “Versions…”.") }
        guard isCommit || ProjectSource.isVersion(version) else { throw failure("“\(version)” can’t be the name of a version.") }
        // Not a clone of ours, or a copy of a local folder
        let origin = Tool.run("/usr/bin/git", ["-C", folder.path, "config", "--get", "remote.origin.url"]).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) }
        if origin != url || !FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await git(["init", "--quiet"], or: "The folder for the sources couldn’t be made.")
            try await git(["remote", "add", "origin", url], or: "The folder for the sources couldn’t be made.")
        }
        let isThere = isCommit && Tool.run("/usr/bin/git", ["-C", folder.path, "cat-file", "-e", version + "^{commit}"]) != nil
        if !isThere { try await git(["fetch", "--quiet", "--refmap=", "--depth", "1", "origin", version], or: "“\(version)” couldn’t be downloaded from \(url).") }
        if isCommit { try await checkThatItIsOurs(version, url) }
        // Before the checkout: if it ends in between, the next one still sees that the version is another
        if let old = head(), old != head(isThere ? version : "FETCH_HEAD") { try await git(["clean", "--quiet", "-d", "-x", "--force", "--force"], or: "The results of the earlier version couldn’t be removed.") }
        try await git(["-c", "advice.detachedHead=false", "checkout", "--quiet", "--force", isThere ? version : "FETCH_HEAD"], or: "The sources couldn’t be unpacked.")
        try await git(["clean", "--quiet", "-d", "--force"], or: "The sources couldn’t be cleaned.")
        if isCommit { guard head() == version else { throw failure("The sources aren’t those of the release.") } }
    }

    /// GitHub also gives out the commits of strangers' copies of a repository under the repository's own address. Ours are those on its main branch, or with a tag.
    private func checkThatItIsOurs(_ commit: String, _ url: String, onAnyBranch: Bool = false) async throws {
        // Only which commits there are, not their files. In a place of its own: git would leave out files in the sources, too, once it was asked for such a part
        let list = work.root.appending(path: "Versions/\(project.name).git"), manager = FileManager.default
        func git(_ arguments: [String]) -> String? { Tool.run("/usr/bin/git", ["-C", list.path] + arguments).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) } }
        func isOurs() -> Bool { git(["merge-base", "--is-ancestor", commit, "refs/heads/main"]) != nil || git(["for-each-ref", "--points-at", commit, "--format=%(refname)", "refs/tags"])?.isEmpty == false
            || onAnyBranch && git(["for-each-ref", "--contains", commit, "--format=%(refname)", "refs/branches"])?.isEmpty == false }
        let message = "The versions of \(project.name) couldn’t be asked for."
        if git(["config", "--get", "remote.origin.url"]) != url {
            try? manager.removeItem(at: list)
            try manager.createDirectory(at: list, withIntermediateDirectories: true)
            for arguments in [["init", "--quiet", "--bare"], ["remote", "add", "origin", url]] { try await self.git(arguments, in: list, or: message) }
        }
        // What was found once stays ours, also without a network
        if isOurs() { return }
        try await self.git(["fetch", "--quiet", "--prune", "--refmap=", "--filter=tree:0", "origin", "+refs/heads/main:refs/heads/main", "+refs/tags/*:refs/tags/*"] + (onAnyBranch ? ["+refs/heads/*:refs/branches/*"] : []), in: list, or: message)
        guard isOurs() else { throw failure("The version \(commit.prefix(8)) isn’t one of ours. Nothing of it was used.") }
    }

    /// The commit that a name stands for. Nil: there is none, as in a new folder.
    private func head(_ name: String = "HEAD") -> String? {
        Tool.run("/usr/bin/git", ["-C", folder.path, "rev-parse", "--verify", "--quiet", name + "^{commit}"]).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) }
    }

    /// Puts our changes on the sources. The next fetch takes them back, so none lands twice.
    private func change() async throws {
        for patch in project.patches ?? [] {
            let name = (patch.file as NSString).lastPathComponent, file = Distribution.bundled.appending(path: name)
            guard let data = try? Data(contentsOf: file), SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == patch.sha256 else { throw failure("The change “\(name)” isn’t the one of the release.") }
            try await git(["apply", "--whitespace=nowarn", file.path], or: "The change “\(name)” doesn’t fit the sources.")
        }
    }

    private func git(_ arguments: [String], in folder: URL? = nil, or message: String) async throws {
        let folder = folder ?? self.folder
        var environment = environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        try await run(["/usr/bin/git", "-C", folder.path] + arguments, in: folder, environment, or: message)
    }

    /// Copies a folder of the user's as it is, with changes that aren't committed. Nothing is ever written there: others may be working in it.
    private func copy(_ source: URL) async throws {
        guard let place = Tool.run("/usr/bin/git", ["-C", source.path, "rev-parse", "--show-prefix"]), let list = Tool.run("/usr/bin/git", ["-C", source.path, "ls-files", "-z", "--cached", "--others", "--exclude-standard"]) else {
            throw failure("\(source.path) isn’t a git repository.")
        }
        // A folder inside of another project may be one that git leaves out there: then its files would be missing without a word
        guard !place.contains(where: { $0 != 0x0A }) else { throw failure("\(source.path) is only a part of another git repository. Choose the folder that the project’s own repository is in.") }
        // Git also names files that were deleted without telling it
        let files = Set(list.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }).filter { (try? FileManager.default.attributesOfItem(atPath: source.appending(path: $0).path))?[.type] as? FileAttributeType ?? .typeDirectory != .typeDirectory }
        guard !files.isEmpty else { throw failure("\(source.path) has no files in its git repository.") }
        let record = folder.appending(path: ".git-copied-files"), manager = FileManager.default
        let commit = Tool.run("/usr/bin/git", ["-C", source.path, "rev-parse", "HEAD"]).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) } ?? ""
        // A clone, the copy of another folder, or another version: it goes away as a whole. Results of other sources are refused by some projects, and used by others without a word
        var previous = (try? JSONDecoder().decode(Copied.self, from: Data(contentsOf: record))) ?? Copied()
        if previous.source != source.path || previous.commit != commit { try? manager.removeItem(at: folder); previous = Copied() }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for gone in previous.files.keys where !files.contains(gone) { try? manager.removeItem(at: folder.appending(path: gone)) }
        var now = Copied(source: source.path, commit: commit)
        for file in files.sorted() {
            try Task.checkCancellation()
            let from = source.appending(path: file), to = folder.appending(path: file), new = try manager.attributesOfItem(atPath: from.path)
            now.files[file] = "\(new[.size] ?? 0) \((new[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) \(new[.posixPermissions] ?? 0) \(new[.type] ?? "")"
            // The same file keeps its date, so that make and Xcode see what has changed
            if now.files[file] == previous.files[file], (try? manager.attributesOfItem(atPath: to.path)) != nil { continue }
            try? manager.removeItem(at: to)
            try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: from, to: to)
            // One that comes later is newer than what was built before it, whatever its own date says. A link has no date of its own to set
            if !previous.files.isEmpty, new[.type] as? FileAttributeType == .typeRegular { try manager.setAttributes([.modificationDate: Date.now], ofItemAtPath: to.path) }
        }
        try JSONEncoder().encode(now).write(to: record)
    }

    /// Tells one version of the sources from another, to know whether all of it is built anew.
    static func version(of item: BuildPlan.Project) -> String {
        switch item.source {
        case .release: item.project.commit ?? ""
        case .version(let version): version
        case .folder(let path): path + " " + (Tool.run("/usr/bin/git", ["-C", path, "rev-parse", "HEAD"]).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) } ?? "")
        case .built(let path): "built " + path
        }
    }

    /// What was copied last time from a folder of the user's: each file with its size, date and rights there.
    private struct Copied: Codable { var source = "", commit = "", files: [String: String] = [:] }

    // MARK: Build

    func build() async throws {
        if case .built = item.source { return }
        guard let steps = project.steps, !steps.isEmpty else { throw failure("The release doesn’t say how it is built.") }
        for step in steps { try await run(["/bin/bash", "-c", step], in: folder, environment, or: "“\(step)” failed.") }
    }

    /// Copies the parts that the board needs to where the next steps look for them.
    func collect() throws {
        for part in item.parts {
            guard let path = project.products?[part] else { throw failure("The release doesn’t say where “\(part)” lies after the build.") }
            let from = try place(of: path, part), to = work.parts.appending(path: (path as NSString).lastPathComponent)
            guard FileManager.default.fileExists(atPath: from.path) else { throw failure("The build has made no “\(part)”.") }
            // The folder was empty at the beginning of the build. One of two with the same name would go away without a word
            guard !FileManager.default.fileExists(atPath: to.path) else { throw failure("There is already another “\(to.lastPathComponent)”.") }
            try FileManager.default.copyItem(at: from, to: to)
        }
    }

    private func place(of path: String, _ part: String) throws -> URL {
        guard case .built(let ready) = item.source else { return folder.appending(path: path).resolvingSymlinksInPath() }
        let name = (path as NSString).lastPathComponent, found = URL(filePath: ready).appending(path: name)
        guard FileManager.default.fileExists(atPath: found.path) else { throw failure("“\(name)” isn’t in the folder with its built parts.") }
        return found.resolvingSymlinksInPath()
    }

    private func run(_ arguments: [String], in folder: URL, _ environment: [String: String], or message: String) async throws {
        do {
            try await Command(arguments: arguments, folder: folder, environment: environment, log: log).run()
        } catch is Command.Failure {
            throw failure(message)
        }
    }

    private func failure(_ what: String) -> Failure { Failure(project: project.name, what: what, log: log) }
}

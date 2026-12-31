import Foundation

/// The lists as they are published on GitHub: a release that our key has signed, whole, or nothing.
/// They name commands that run on this Mac. So they come from this one repository only, and nothing of them is used before the signature is right and `ListsCheck` has looked at them.
nonisolated struct PublishedLists: Sendable {
    /// Which lists they are.
    struct Version: Hashable, Sendable {
        let tag: String
        let commit: String
        /// The release's number, and the day on which it was signed.
        let number: Int
        let date: String
        var text: String { commit.isEmpty ? tag : "\(tag) (\(commit.prefix(8)))" }
    }

    /// Why these lists aren't used, in a sentence for the user.
    struct Failure: LocalizedError, Equatable { let errorDescription: String? }

    static let repository = "pitayaOS/distribution-pitayaOS"
    /// The largest of the files has 22 KB.
    static let mostInFile = 1 << 20
    private static let mostFiles = 100

    /// Gets what is at an address. Another one only in tests.
    var get: @Sendable (URL) async throws -> Data = Self.download
    var patience = Duration.seconds(10)
    /// The app's own. What they have of commands, start arguments and strange files is all that is allowed.
    var own = Distribution.bundled
    /// Where the last ones stay that were right. Nil keeps nothing.
    var kept: KeptLists?
    /// Whose signature counts. Others only in tests.
    var keys = ReleaseSignature.keys

    /// The newest release: from GitHub, or the last one from there if that is newer than the app's own. Never an older one than this Mac has had: whoever holds GitHub back, or puts an old release there, must not bring back a fault that is cured.
    @concurrent func newest() async throws -> Distribution {
        let limits = limits(), old = await lastOnes()
        do {
            let new = try await inTime { try await fetch() }
            for limit in limits { try limit.check(new.version, new.files[SignedList.name]) }
            if new.version.number != old?.version.number { kept?.keep(new.files, commit: new.version.commit) }
            return new.distribution(from: .web(new.version))
        } catch {
            // Those of this Mac have to be newer than the app's own, by the same rule
            guard let old, !Task.isCancelled, limits.filter(\.isOwn).allSatisfy({ old.version.number > $0.number && !Distribution.isOlder(old.version.tag, than: $0.release) }) else { throw error }
            return old.distribution(from: .kept(old.version, reason: error.localizedDescription))
        }
    }

    /// What nothing may be older than.
    private struct Limit {
        let number: Int, release: String
        /// The signed bytes, if a release with the same number is fine as long as it is the same one.
        let same: Data?
        let isOwn: Bool

        func check(_ version: Version, _ list: Data?) throws {
            guard version.number >= number, !Distribution.isOlder(version.tag, than: release) else { throw Failure(errorDescription: "GitHub has only an older release.") }
            guard version.number > number || same == list else { throw same == nil ? Failure(errorDescription: "GitHub has only an older release.") : PublishedLists.wrong("two releases have number \(number).") }
        }
    }

    /// The signatures alone count here, whatever else is wrong with the lists beside them: a damaged file, or an app that knows other things, must not open the way back.
    private func limits() -> [Limit] {
        func signed(_ read: (String) throws -> Data) -> (SignedList, Data)? {
            guard let data = try? read(SignedList.name), let seal = try? read(SignedList.signature), (try? ReleaseSignature.check(seal, of: data, keys: keys)) != nil, let list = try? JSONDecoder().decode(SignedList.self, from: data), list.isWellFormed else { return nil }
            return (list, data)
        }
        func ownFile(_ name: String) throws -> Data { try (try? Data(contentsOf: own.appending(path: name))) ?? Data(contentsOf: own.appending(path: (name as NSString).lastPathComponent)) }
        var limits: [Limit] = []
        // The app's own may have been changed since their signature. Then they come after it, and only a later release is newer
        let mine = signed(ownFile), release = (try? JSONDecoder().decode(Entries.self, from: ownFile("release.json")))?.release ?? "0"
        let isWhole = mine.map { mine in mine.0.files.keys.allSatisfy { name in (try? ownFile(name)).map { mine.0.names($0, as: name) } ?? false } } ?? false
        limits.append(Limit(number: mine?.0.number ?? 0, release: release, same: isWhole ? mine?.1 : nil, isOwn: true))
        if let kept, let last = signed(kept.read) { limits.append(Limit(number: last.0.number, release: last.0.release, same: last.1, isOwn: false)) }
        return limits
    }

    // MARK: Steps

    private struct Release {
        let lists: Distribution, version: Version, files: [String: Data]
        func distribution(from origin: Distribution.Origin) -> Distribution {
            var lists = lists
            lists.origin = origin
            return lists
        }
    }

    private func inTime(_ work: @escaping @Sendable () async throws -> Release) async throws -> Release {
        try await withThrowingTaskGroup(of: Release.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: patience)
                throw Failure(errorDescription: "GitHub doesn’t answer.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func fetch() async throws -> Release {
        // One commit for all files: a tag could be moved while they are fetched
        let (tag, commit) = try await newestTag()
        return try await gather(tag: tag, commit: commit) { try await ask("https://raw.githubusercontent.com/\(Self.repository)/\(commit)/\($0)") }
    }

    /// What this Mac kept goes through the same checks again: somebody may have changed it there, or this app may know more than the last one.
    private func lastOnes() async -> Release? {
        guard let kept else { return nil }
        return try? await gather(tag: nil, commit: kept.commit ?? "") { try kept.read($0) }
    }

    /// First the signature, then each file's sum, and only then what the files say.
    private func gather(tag: String?, commit: String, take: @escaping @Sendable (String) async throws -> Data) async throws -> Release {
        async let seal = take(SignedList.signature)
        let list: Data, signature: Data
        do { (list, signature) = try await (take(SignedList.name), seal) } catch let failure as Failure where failure == Self.notThere { throw Self.unsigned }
        do { try ReleaseSignature.check(signature, of: list, keys: keys) } catch {
            throw switch error {
            case .unreadable: Self.unsigned
            case .strangeKey: Failure(errorDescription: "The newest release is signed with a key that this app doesn’t know.")
            case .wrong: Failure(errorDescription: "The newest release has a wrong signature.")
            }
        }
        guard let signed = try? JSONDecoder().decode(SignedList.self, from: list), signed.isWellFormed, signed.files.count <= Self.mostFiles else { throw Self.unreadable }
        if let tag, tag != signed.release { throw Self.wrong("the tag \(tag) has release \(signed.release).") }
        let takeRight: @Sendable (String) async throws -> (String, Data) = { name in
            let data = try await take(name)
            guard signed.names(data, as: name) else { throw Failure(errorDescription: "The newest release isn’t the one that was signed: \(name) is another.") }
            return (name, data)
        }

        // A newer format can have other files: so this one first
        let release = try await takeRight("release.json").1
        guard let entries = try? JSONDecoder().decode(Entries.self, from: release) else { throw Self.unreadable }
        guard entries.schema <= ReleaseFile.schema else { throw Self.newerApp }
        guard entries.schema == ReleaseFile.schema else { throw Failure(errorDescription: "The published release is older than this app.") }
        if entries.release != signed.release { throw Self.wrong("release \(signed.release) has the lists of \(entries.release).") }
        let names = signed.files.keys.filter { $0 != "release.json" }
        for name in names.sorted() where ![ListsSum.macOSPlace, ListsSum.boardPlace, ListsSum.layerPlace].contains(where: { name.wholeMatch(of: $0) != nil }) { throw Self.wrong("“\(name)” is no place for a list.") }
        var files = [SignedList.name: list, SignedList.signature: signature, "release.json": release]
        try await withThrowingTaskGroup(of: (String, Data).self) { group in
            for name in names { group.addTask { try await takeRight(name) } }
            for try await (name, data) in group { files[name] = data }
        }

        let folder = FileManager.default.temporaryDirectory.appending(path: "Lists-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try KeptLists.write(files, to: folder)
        let sum = ListsSum(folder)
        if let problem = ListsCheck.problems(in: sum).first { throw Self.wrong(problem) }
        if let name = Set(signed.files.keys).subtracting(sum.names).min() { throw Self.wrong("nothing uses \(name).") }
        // A release of our own names only what everybody can download
        if let project = sum.macOS.values.flatMap({ $0["projects"].list }).first(where: { !$0.has("url") || !$0.has("commit") }) { throw Self.wrong("\(project["name"].text) isn’t published yet.") }
        guard ListsCheck.Known(ListsSum(own)).strangers(in: ListsCheck.Known(sum)).isEmpty else { throw Self.newerApp }
        do {
            return Release(lists: try Distribution.load(from: folder), version: Version(tag: signed.release, commit: commit, number: signed.number, date: signed.date), files: files)
        } catch {
            throw Self.wrong(error.localizedDescription)
        }
    }

    /// The highest tag, as each release gets one with its number. What is on a branch is never used.
    private func newestTag() async throws -> (String, String) {
        struct Named: Decodable { struct Commit: Decodable { let sha: String }; let name: String; let commit: Commit }
        // Asked first and read then: what the network says must not be lost
        let list = try await ask("https://api.github.com/repos/\(Self.repository)/tags?per_page=100")
        guard let tags = try? JSONDecoder().decode([Named].self, from: list) else { throw Self.unreadable }
        guard let newest = tags.filter({ $0.name.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil }).max(by: { Distribution.isOlder($0.name, than: $1.name) }) else { throw Failure(errorDescription: "GitHub has no release yet.") }
        guard newest.commit.sha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw Self.unreadable }
        return (newest.name, newest.commit.sha)
    }

    private func ask(_ address: String) async throws -> Data {
        guard let address = URL(string: address) else { throw Self.unreadable }
        let data = try await get(address)
        guard data.count <= Self.mostInFile else { throw Self.unreadable }
        return data
    }

    /// As much of release.json as is needed before the rest is there. Also a newer format has these.
    private struct Entries: Decodable { let schema: Int, release: String }

    static let notThere = Failure(errorDescription: "GitHub doesn’t have the files of this release.")
    private static let unsigned = Failure(errorDescription: "The newest release isn’t signed.")
    private static let newerApp = Failure(errorDescription: "The newest release needs a newer version of this app.")
    private static let unreadable = Failure(errorDescription: "GitHub’s answer can’t be read.")
    private static func wrong(_ what: String) -> Failure { Failure(errorDescription: "The newest release has a mistake: \(what)") }

    // MARK: The network

    static let download: @Sendable (URL) async throws -> Data = { address in
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 8
        settings.urlCache = nil
        let session = URLSession(configuration: settings, delegate: NoDetours(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, answer) = try await session.data(from: address)
            switch (answer as? HTTPURLResponse)?.statusCode {
            case 200: return data
            case 403, 429: throw Failure(errorDescription: "GitHub answers no more questions for now.")
            case 404: throw notThere
            default: throw Failure(errorDescription: "GitHub has a fault at the moment.")
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            // Whatever it was, also if macOS or a firewall refuses it. A cancelled question is asked by nobody any more
            throw Failure(errorDescription: "GitHub couldn’t be reached.")
        }
    }

    /// None of these addresses leads to another one. If one does, somebody else would answer.
    private final class NoDetours: NSObject, URLSessionTaskDelegate {
        // Not in its async form: Swift 6.4's compiler crashes on that
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }
}

/// The last lists from GitHub that were right, with their signature.
nonisolated struct KeptLists: Sendable {
    let folder: URL
    private static let commitName = "commit"

    /// Not among the caches: a clean-up would let an older release in again.
    static var standard: KeptLists { KeptLists(folder: .applicationSupportDirectory.appending(path: "\(Bundle.main.bundleIdentifier ?? "io.xcr.pitayaOS-Installer")/Lists")) }

    /// The commit that they came from. It isn't signed, and is only shown: they are just as good without it.
    var commit: String? { (try? read(Self.commitName)).map { String(decoding: $0, as: UTF8.self) }.flatMap { $0.wholeMatch(of: /[0-9a-f]{40}/) == nil ? nil : $0 } }

    func read(_ name: String) throws -> Data { try Data(contentsOf: folder.appending(path: name)) }

    /// All of them or none. If it fails, the next start asks GitHub again.
    func keep(_ files: [String: Data], commit: String) {
        let manager = FileManager.default, new = folder.deletingLastPathComponent().appending(path: "Lists-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: new) }
        do {
            try Self.write(files.merging([Self.commitName: Data(commit.utf8)]) { $1 }, to: new)
            if manager.fileExists(atPath: folder.path) { _ = try manager.replaceItemAt(folder, withItemAt: new) } else { try manager.moveItem(at: new, to: folder) }
        } catch {}
    }

    static func write(_ files: [String: Data], to folder: URL) throws {
        for (name, data) in files {
            let place = folder.appending(path: name)
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: place)
        }
    }
}

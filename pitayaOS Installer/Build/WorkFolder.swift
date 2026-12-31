import Foundation

/// Where the app keeps sources, what is built from them, and the logs. All of it can be deleted; the next build then takes longer.
/// Its path has no space: some of the projects' tools don't take one.
nonisolated struct WorkFolder: Sendable {
    let root: URL

    static let standard = WorkFolder(root: .cachesDirectory.appending(path: "io.xcr.pitayaOS-Installer"))

    var sources: URL { root.appending(path: "Sources") }
    var parts: URL { root.appending(path: "Parts") }
    var logs: URL { root.appending(path: "Logs") }

    func source(of project: String) -> URL { sources.appending(path: project) }
    func log(of project: String) -> URL { logs.appending(path: "\(project).log") }

    func create() throws {
        for folder in [sources, parts, logs] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    }
}

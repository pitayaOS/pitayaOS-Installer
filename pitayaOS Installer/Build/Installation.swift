import Foundation

/// What was installed, as the new macOS keeps it: without it nobody could say later which parts and options an update has to have. Nothing in it says whose board it is.
nonisolated struct Installation: Codable, Hashable, Sendable {
    struct Lists: Codable, Hashable, Sendable {
        /// "GitHub", "app" or "folder".
        let from: String
        var tag: String?
        var commit: String?
    }

    struct MacOS: Codable, Hashable, Sendable {
        let version, build: String
        /// As Apple's RestoreVersion.plist has it. The trees need it, and it is only in Apple's installer.
        let longVersion: String
    }

    struct Project: Codable, Hashable, Sendable {
        let commit: String?
        /// A version of one's own, from a folder or by another name. Its path stays out.
        var own: Bool?
    }

    static let schema = 1, place = "Library/Application Support/pitayaOS/Installation.json"

    var schema = Self.schema
    let release: String
    let lists: Lists
    let board: String
    let macOS: MacOS
    /// What macOS calls the machine.
    let model: String
    let options: [String: String]
    let projects: [String: Project]
    /// The number of the set, as the job of PitayaSetup has it.
    let set: Int

    init(plan: BuildPlan, version: String, build: String, longVersion: String, model: String, set: Int) {
        release = plan.release
        lists = plan.lists
        board = plan.board.id
        macOS = MacOS(version: version, build: build, longVersion: longVersion)
        self.model = model
        options = plan.options.mapValues(\.word)
        projects = Dictionary(uniqueKeysWithValues: plan.projects.map { ($0.project.name, $0.source == .release ? Project(commit: $0.project.commit) : Project(commit: nil, own: true)) })
        self.set = set
    }

    var data: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self) + Data("\n".utf8)
        }
    }
}

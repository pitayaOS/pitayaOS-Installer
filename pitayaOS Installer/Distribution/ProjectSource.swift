import Foundation

/// Where the sources of a project come from.
nonisolated enum ProjectSource: Hashable, Codable, Sendable {
    /// The commit that the release names.
    case release
    /// Another commit, branch or tag of the same repository.
    case version(String)
    /// A folder on this Mac, with the changes that are in it.
    case folder(String)
    /// A folder on this Mac with parts that are built already. They are taken as they are.
    case built(String)

    /// It goes to git: a name that begins with "-" would be an option.
    static func isVersion(_ text: String) -> Bool {
        // What strangers ask us to take in lies under pull/, in our own repository
        text.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\/-]*/) != nil && !text.contains("..") && text.prefixMatch(of: /(refs\/)?pull\//) == nil
    }

    func title(for project: MacOSFile.Project) -> String {
        switch self {
        case .release: project.tag ?? project.commit.map { String($0.prefix(8)) } ?? "Not published yet"
        case .version(let version): version
        case .folder(let path): "Folder “\((path as NSString).lastPathComponent)”"
        case .built(let path): "Built parts in “\((path as NSString).lastPathComponent)”"
        }
    }

    /// The whole path of a folder, for where there is room.
    var path: String? {
        switch self {
        case .release, .version: nil
        case .folder(let path), .built(let path): (path as NSString).abbreviatingWithTildeInPath
        }
    }

    var isBuilt: Bool { if case .built = self { true } else { false } }

    /// Whether there is anything to take from there.
    func has(_ project: MacOSFile.Project) -> Bool {
        switch self {
        case .release: project.isPublished
        case .version: project.url != nil
        case .folder, .built: true
        }
    }
}

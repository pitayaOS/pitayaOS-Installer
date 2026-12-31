// swift Tools/check_lists.swift
// Whether anybody can download what the app's lists name: every commit is fetched without a login. Exit code 1 if one can't be, or if a project has no address.
import Foundation

struct List: Decodable {
    struct Project: Decodable { let name: String, repository: String?, url: String?, commit: String? }
    let projects: [Project]?
}

let app = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "pitayaOS Installer")
let clean = ["PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_ASKPASS": "/usr/bin/false"]

func git(_ arguments: [String]) throws -> Bool {
    let git = Process(); git.executableURL = URL(filePath: "/usr/bin/git"); git.arguments = arguments; git.environment = clean
    git.standardError = FileHandle.nullDevice
    try git.run(); git.waitUntilExit()
    return git.terminationStatus == 0
}

var missing = 0
for folder in ["Lists"] {
    for file in try FileManager.default.contentsOfDirectory(at: app.appending(path: folder), includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where file.pathExtension == "json" {
        for project in try JSONDecoder().decode(List.self, from: Data(contentsOf: file)).projects ?? [] {
            var problem: String? = "has no address"
            if let address = project.repository ?? project.url, let commit = project.commit {
                let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: copy) }
                let url = address.hasPrefix("https://") ? address : "https://github.com/" + address
                let isThere = try git(["init", "--quiet", copy.path]) && git(["-C", copy.path, "fetch", "--quiet", "--depth", "1", "--filter=tree:0", url, commit])
                problem = isThere ? nil : "\(commit) can’t be downloaded from \(url)"
            }
            if let problem { missing += 1; print("\(file.lastPathComponent): \(project.name) \(problem)") }
        }
    }
}
print(missing == 0 ? "Everything can be downloaded." : "\(missing) can’t be downloaded.")
exit(missing == 0 ? 0 : 1)

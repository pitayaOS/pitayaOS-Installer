import Foundation

/// The parts that go onto the drive of a macOS that runs already, laid out as they lie there, and a list that says the rest: owners, rights and start arguments.
/// Only for builds that end with the parts. An installer puts these files in place itself.
nonisolated struct FilesForMacOS: Sendable {
    let plan: BuildPlan
    /// The folder with the built parts. The new folder and the list go into it, too.
    let parts: URL

    struct Failure: LocalizedError { let errorDescription: String? }

    static let folderName = "Files for macOS", listName = "Files for macOS.txt"

    func make() throws {
        let files = plan.files, manager = FileManager.default, root = parts.appending(path: Self.folderName)
        guard !files.isEmpty else { return }
        for (name, place) in files {
            guard Self.isPath(place.to), place.mode.map(Self.isMode) ?? true else { throw Failure(errorDescription: "The lists give “\(name)” a place or rights that can’t be right.") }
            let from = parts.appending(path: name), to = root.appending(path: String(place.to.dropFirst()))
            guard !manager.fileExists(atPath: to.path) else { throw Failure(errorDescription: "The lists give two parts the same place: “\(place.to)”.") }
            try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: from, to: to)
            if let mode = place.mode.flatMap({ Int($0, radix: 8) }) { try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: to.path) }
        }
        try Data(list(files.map(\.place)).utf8).write(to: parts.appending(path: Self.listName))
    }

    /// It becomes a path below our folder: nothing may lead out of it.
    static func isPath(_ text: String) -> Bool {
        let names = text.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return text.hasPrefix("/") && !names.isEmpty && names.allSatisfy { !["", ".", ".."].contains($0) } && !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    static func isMode(_ text: String) -> Bool { text.wholeMatch(of: /[0-7]{3}/) != nil }

    private func list(_ places: [MacOSFile.Project.Place]) -> String {
        func row(_ place: MacOSFile.Project.Place) -> String {
            [(place.owner ?? "any").padding(toLength: 12, withPad: " ", startingAt: 0), (place.mode ?? "as is").padding(toLength: 7, withPad: " ", startingAt: 0), place.to].joined()
        }
        var text = """
        These files go onto the macOS of your \(plan.board.name). In the folder “\(Self.folderName)” each lies where it belongs on the drive.
        This Mac can’t give them their owner: do that on the \(plan.board.name), as root. Remove an old bundle or app before you put the new one there.

        Owner       Rights Place
        \(places.map(row).joined(separator: "\n"))

        """
        let first = places.filter { $0.update == .beforeKernel }
        if !first.isEmpty { text += "\nWhen you update, put these in place before you restart with the new kernel collection:\n\(first.map(\.to).joined(separator: "\n"))\n" }
        let arguments = plan.bootArguments(for: .macOS)
        if !arguments.isEmpty { text += "\nStart arguments that the lists name as needed. Your boot loader may need more:\n\(arguments.joined(separator: " "))\n" }
        if !plan.advisedBootArguments.isEmpty { text += "\nAdvised:\n\(plan.advisedBootArguments.joined(separator: " "))\n" }
        return text
    }
}

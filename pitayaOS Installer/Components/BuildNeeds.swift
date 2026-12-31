import Foundation

/// What has to be on this Mac for a board with these options, and which projects are built.
nonisolated struct BuildNeeds: Equatable, Sendable {
    var kinds: [ComponentKind] = []
    var homebrewPackages: [String] = []
    var firmwareFiles: [String] = []
    var firmwarePackages: [RadioFirmware.Package] = []
    /// The address of a page with it.
    var firmwareLicense: String?
    var projects: [MacOSFile.Project] = []
    /// Parts that the board needs and no project of this list makes.
    var unknownParts: [String] = []

    init() {}

    init(list: MacOSFile, board: Board, values: OptionValues) {
        let parts = board.parts(with: values)
        projects = Self.ordered(list.projects.filter { !parts.isDisjoint(with: $0.builds) }, among: list.projects)
        unknownParts = parts.subtracting(projects.flatMap(\.builds)).sorted()
        let names = Set(projects.map(\.name))
        var found = Set<ComponentKind>()
        for requirement in list.requirements where requirement.status != .planned {
            if case .projects(let some) = requirement.needed, names.isDisjoint(with: some) { continue }
            guard let kind = ComponentKind(requirement: requirement.id) else { continue }
            found.insert(kind)
            homebrewPackages += requirement.packages ?? []
        }
        let firmware = board.components(with: values).compactMap(\.firmware)
        firmwareFiles = firmware.flatMap(\.files)
        firmwarePackages = firmware.flatMap { $0.packages ?? [] }
        firmwareLicense = firmware.compactMap(\.license).first
        if !firmwareFiles.isEmpty { found.insert(.radioFirmware) }
        kinds = ComponentKind.allCases.filter(found.contains)
    }

    /// What the lists don't say how to build.
    var unbuildable: [String] { projects.filter { !$0.canBeBuilt }.map(\.name) + unknownParts }

    /// With the projects that they use, each of those before the ones that use it.
    static func ordered(_ projects: [MacOSFile.Project], among all: [MacOSFile.Project]) -> [MacOSFile.Project] {
        var result: [MacOSFile.Project] = [], begun = Set<String>()
        func add(_ project: MacOSFile.Project) {
            guard begun.insert(project.name).inserted else { return }
            for name in project.uses ?? [] { all.first { $0.name == name }.map(add) }
            result.append(project)
        }
        projects.forEach(add)
        return result
    }
}

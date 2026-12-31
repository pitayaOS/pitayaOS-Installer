import Foundation

nonisolated struct Board: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let chip: String?
    /// On which kind of it this was tried.
    let tested: String?
    let status: TestStatus
    /// The picture's name in the asset catalog.
    let picture: String?
    var options: [BoardOption]
    let components: [BoardFile.Component]
    let missing: [BoardFile.Missing]
    /// Fetched from its maker when the image is made.
    let boardFirmware: MacOSFile.BoardFirmware?
    /// The builds of macOS that it goes with.
    let builds: Set<String>
    private let isDescribed: Bool

    /// Without a description nobody knows what to build, and what never ran isn't offered.
    var isAvailable: Bool { isDescribed && status != .untested && status != .planned }

    /// What stands in the way of an installer.
    var blocking: [BoardFile.Missing] { missing.filter(\.blocks) }

    /// `file`: what it has with this build of macOS. Nil: nobody has written that down yet.
    init(entry: ReleaseFile.Board, file: BoardFile?, build: String? = nil) {
        id = entry.id
        name = entry.name
        chip = file?.chip
        tested = file?.tested
        status = build.map { entry.macOS?[$0] ?? .untested } ?? entry.macOS?.values.first ?? .untested
        // What nobody has tried together isn't offered
        builds = Set((entry.macOS ?? [:]).filter { $0.value != .untested && $0.value != .planned }.keys)
        boardFirmware = file?.boardFirmware
        picture = entry.picture.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        options = file?.options.map(BoardOption.init) ?? []
        components = file?.components ?? []
        missing = file?.missing ?? []
        isDescribed = file != nil
    }

    /// The components that are built with these options.
    func components(with values: OptionValues) -> [BoardFile.Component] {
        components.filter { component in
            guard let option = component.option else { return component.needed != .option }
            return isChosen(option, in: values)
        }
    }

    /// Whether an option has a value, as the lists write it: "graphics=on".
    func isChosen(_ text: String, in values: OptionValues) -> Bool {
        let wanted = text.split(separator: "=", maxSplits: 1).map(String.init)
        return wanted.count == 2 && options.first { $0.id == wanted[0] }?.value(in: values, of: self).word == wanted[1]
    }

    /// The names of the parts for these options.
    func parts(with values: OptionValues) -> Set<String> {
        Set(components(with: values).flatMap { component in
            let choice = options.first { $0.id == component.chosenBy }?.value(in: values, of: self).word
            return component.builds + [choice.flatMap { component.oneOf?[$0] }].compactMap(\.self)
        })
    }
}

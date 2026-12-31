import Foundation

/// What a board has with a macOS: the files that it stands on, added up. Everybody works with this sum and nobody with a single file: what moves from one file to another can't slip past a rule that way.
/// Nothing replaces anything. The same as in Tools/check.py of distribution-pitayaOS.
nonisolated struct ListsSum: Sendable {
    struct Sum: Sendable {
        /// The board's `id`, and the build of macOS.
        let board, build: String
        /// chip, status, tested, missing, components, options and boardFirmware.
        let total: JSON
        var components: [JSON] { total["components"].list }
        var options: [JSON] { total["options"].list }
        /// The parts of the components, with or without an option.
        var parts: Set<String> { Set(components.flatMap(ListsSum.parts)) }
    }

    private(set) var release = JSON.null
    /// By build.
    private(set) var macOS: [String: JSON] = [:]
    private(set) var sums: [Sum] = []
    private(set) var wrong: [String] = []
    private let folder: URL
    private var read: [String: JSON] = [:]
    /// Every file that was looked for.
    var names: Set<String> { Set(read.keys) }

    init(_ folder: URL) {
        self.folder = folder
        release = load("release.json", /release\.json/)
        guard release["schema"].whole == Int64(ReleaseFile.schema) else {
            wrong.append("release.json has the format \(release["schema"].short). This app knows format \(ReleaseFile.schema).")
            return
        }
        for entry in release["macOS"].list { macOS[entry["build"].text] = load(entry["file"].text, Self.macOSPlace) }
        for board in release["boards"].list where board.has("file") { addUp(board) }
    }

    nonisolated(unsafe) static let macOSPlace = /macOS\/[A-Za-z0-9]+\.json/, boardPlace = /boards\/[a-z0-9]+\/[a-z0-9]+\.json/, layerPlace = /common\.json|chips\/[a-z0-9]+\.json/

    static func parts(of component: JSON) -> [String] { component["builds"].strings + component["oneOf"].object.values.map(\.text) }

    /// What moves the cursor, turns the text around or isn't seen at all. A line's end counts, too: no text has one.
    static func isUnseen(_ sign: Unicode.Scalar) -> Bool {
        switch sign.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .lineSeparator, .paragraphSeparator, .unassigned: true
        case .spaceSeparator: sign != " "
        default: false
        }
    }

    /// A file, once.
    private mutating func load(_ name: String, _ place: Regex<Substring>) -> JSON {
        if let old = read[name] { return old }
        read[name] = .null
        guard name.wholeMatch(of: place) != nil else { wrong.append("“\(name)” is no place for a list."); return .null }
        // In the app's resources all files lie in one folder
        guard let data = (try? Data(contentsOf: folder.appending(path: name))) ?? (try? Data(contentsOf: folder.appending(path: (name as NSString).lastPathComponent))) else { wrong.append("\(name) isn’t there."); return .null }
        guard let file = try? JSONDecoder().decode(JSON.self, from: data), case .object = file else { wrong.append("\(name) can’t be read."); return .null }
        if String(decoding: data, as: UTF8.self).contains(/\/(Users|home)\/[a-z]/) { wrong.append("\(name): a user’s folder is in it.") }
        // They could hide something from whoever reads the lists before the signature
        if let text = file.texts.first(where: { $0.unicodeScalars.contains(where: Self.isUnseen) }) { wrong.append("\(name): a sign that nobody can see in “\(String(String.UnicodeScalarView(text.unicodeScalars.filter { !Self.isUnseen($0) })).prefix(60))”.") }
        read[name] = file
        return file
    }

    private mutating func addUp(_ entry: JSON) {
        let id = entry["id"].text, name = entry["file"].text, board = load(name, Self.boardPlace), on = board["on"].strings
        guard board != .null else { return }
        if board["manufacturer"] != entry["manufacturer"] || board["id"] != entry["id"] { wrong.append("\(name): another board than release.json says.") }
        if on.isEmpty || Set(on).count != on.count { wrong.append("\(name): “on” names nothing, or one file twice.") }
        let layers = on.map { ($0, load($0, Self.layerPlace)) } + [(name, board)], chips = layers.map(\.1).filter { $0.has("chip") }
        if chips.count != 1 || !on.contains("common.json") { wrong.append("\(name): it doesn’t stand on common.json and one chip.") }
        if layers.dropLast().contains(where: { $0.1.has("on") }) { wrong.append("\(name): a file that it stands on stands on others.") }
        guard !entry["macOS"].object.isEmpty else { wrong.append("\(id): no macOS goes with it."); return }
        for (build, status) in entry["macOS"].object.sorted(by: { $0.key < $1.key }) {
            guard let system = macOS[build] else { wrong.append("\(id): there is no list for macOS \(build)."); continue }
            var components: [JSON] = [], options: [JSON] = [], firmware: [JSON] = [], gone = Set<String>()
            for (place, layer) in layers {
                for component in layer["components"].list {
                    if fits(component, system["version"].text, "\(place): \(component["id"].text)") {
                        var own = component.object
                        own["macOS"] = nil
                        components.append(.object(own))
                    } else if component.has("option") { gone.insert(Self.option(of: component)) }
                }
                options += layer["options"].list
                if layer.has("boardFirmware") { firmware.append(layer["boardFirmware"]) }
            }
            if firmware.count > 1 { wrong.append("\(name): two files for the board’s own firmware.") }
            // An option goes with its component, unless something else still asks for it
            let asked = Set(components.map(Self.option) + components.map { $0["chosenBy"].text } + system["bootArguments"]["arguments"].list.map(Self.option))
            options.removeAll { gone.subtracting(asked).contains($0["id"].text) }
            for things in [components, options] { for id in Set(things.map { $0["id"].text }).sorted() where things.count(where: { $0["id"].text == id }) > 1 { wrong.append("\(entry["id"].text) with macOS \(system["version"].text): \(id) is there twice.") } }
            sums.append(Sum(board: id, build: build, total: .object(["chip": chips.first?["chip"] ?? .text(""), "status": status, "tested": board.has("tested") ? board["tested"] : .text(""), "missing": board.has("missing") ? board["missing"] : .list([]),
                                                                    "components": .list(components), "options": .list(options), "boardFirmware": firmware.last ?? .null])))
        }
    }

    /// The word before the “=” of "video=on".
    private static func option(of thing: JSON) -> String { String(thing["option"].text.prefix { $0 != "=" }) }

    /// Whether a component is for this macOS.
    private mutating func fits(_ component: JSON, _ version: String, _ place: String) -> Bool {
        guard component.has("macOS") else { return true }
        let span = component["macOS"], from = Self.numbers(span["from"].text), before = Self.numbers(span["before"].text)
        guard !span.object.isEmpty, span.object.values.allSatisfy({ Self.numbers($0.text) != nil }) else { wrong.append("\(place): the range of macOS is none."); return false }
        if let from, let before, !from.lexicographicallyPrecedes(before) { wrong.append("\(place): the range of macOS is empty.") }
        let own = Self.numbers(version) ?? []
        return !own.lexicographicallyPrecedes(from ?? []) && before.map { own.lexicographicallyPrecedes($0) } ?? true
    }

    /// Part by part, so 26.10 is behind 26.9, and 27 is 27.0.
    static func numbers(_ version: String) -> [Int]? {
        guard version.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil else { return nil }
        var numbers = version.split(separator: ".").map { Int($0) ?? .max }
        while numbers.last == 0 { numbers.removeLast() }
        return numbers
    }
}

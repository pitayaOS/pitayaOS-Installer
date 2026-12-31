import Foundation

/// What lists from GitHub have in place of the app's own: everybody can see before a build what has changed since the app was made. It compares the sums, so a line in a file for many boards shows its effect on this one.
nonisolated enum ListsChange {
    static func rows(from own: ListsSum, to new: ListsSum, board: String, build: String) -> [(String, String)] {
        guard let after = new.sums.first(where: { $0.board == board && $0.build == build }), let system = new.macOS[build] else { return [] }
        guard let before = own.sums.first(where: { $0.board == board && $0.build == build }), let old = own.macOS[build] else { return [("macOS \(system["version"].text)", "This app has no list of its own for it")] }
        var rows: [(String, String)] = []

        // The projects first: they are what people look for
        rows += things(old["projects"], system["projects"], "name") { project, was in
            var rows: [(String, String)] = []
            if was["url"] != project["url"] { rows.append((project["name"].text, "From \(project["url"].short)")) }
            if was["commit"] != project["commit"] { rows.append((project["name"].text, "\(was["commit"].text.prefix(8)) → \(project["commit"].text.prefix(8))")) }
            return rows + keys(project["name"].text, was, project, but: ["url", "commit", "note"])
        }
        rows += things(before.total["components"], after.total["components"], "id") { component, was in keys(title(component), was, component, but: ["note", "firmware"]) + (was["firmware"] == component["firmware"] ? [] : [(title(component), "Other files for the radio chip")]) }
        rows += things(before.total["options"], after.total["options"], "id") { option, was in keys(title(option), was, option, but: ["note"]) }
        rows += things(before.total["missing"], after.total["missing"], "id") { missing, was in keys("Not there yet", was, missing, but: []) }
        for (key, name) in [("status", "How well tested"), ("tested", "Tested on"), ("chip", "Chip")] where before.total[key] != after.total[key] { rows.append((name, after.total[key].short)) }

        func words(_ list: JSON) -> Set<String> { Set(list["bootArguments"]["arguments"].list.map { "\($0["value"].text)\($0.has("stages") ? " (\($0["stages"].short))" : "")\($0.has("option") ? " with \($0["option"].text)" : "")\($0.has("with") ? " with \($0["with"].text)" : "")\($0["needed"] == .bool(false) && !$0.has("option") ? " (only for trials)" : "")" }) }
        func kexts(_ list: JSON) -> Set<String> { Set(list["appleKexts"].object.filter { $0.value["status"].text != "planned" }.flatMap { group in group.value["leaveOut"].list.map { "\($0["identifier"].text) left out with \($0["with"].text)" } + group.value["identifiers"].strings.map { "\($0)\(["with", "only"].map { group.value.has($0) ? " \($0) \(group.value[$0].text)" : "" }.joined())" } }) }
        for (name, old, new) in [("Start arguments", words(old), words(system)), ("Apple’s drivers", kexts(old), kexts(system))] {
            let more = new.subtracting(old).sorted(), fewer = old.subtracting(new).sorted()
            if !more.isEmpty { rows.append(("\(name), new", more.joined(separator: ", "))) }
            if !fewer.isEmpty { rows.append(("\(name), gone", fewer.joined(separator: ", "))) }
        }
        if before.total["boardFirmware"] != after.total["boardFirmware"] { rows.append(("The board’s files", "Another version, from \(after.total["boardFirmware"]["from"].short)")) }
        if old["minimumDriveBytes"] != system["minimumDriveBytes"] { rows.append(("Smallest drive", "\(system["minimumDriveBytes"].short) bytes")) }
        return rows
    }

    private static func title(_ thing: JSON) -> String { thing["title"].text.isEmpty ? thing["id"].text : thing["title"].text }

    private static func things(_ old: JSON, _ new: JSON, _ key: String, _ compare: (JSON, JSON) -> [(String, String)]) -> [(String, String)] {
        func name(_ thing: JSON) -> String { key == "id" ? title(thing) : thing[key].text }
        let gone = old.list.filter { was in !new.list.contains { $0[key] == was[key] } }.map { (name($0), "Not there any more") }
        return new.list.flatMap { thing in old.list.first { $0[key] == thing[key] }.map { compare(thing, $0) } ?? [(name(thing), thing.has("what") ? "New: \(thing["what"].text)" : "New\(thing.has("commit") ? ": \(thing["commit"].text.prefix(8))" : "")")] } + gone
    }

    private static func keys(_ name: String, _ old: JSON, _ new: JSON, but others: Set<String>) -> [(String, String)] {
        Set(old.object.keys).union(new.object.keys).subtracting(others).sorted().filter { old[$0] != new[$0] }.map { key in
            // What a person is warned of is theirs to read as a whole
            key == "lowersProtection" || key == "what" ? (name, new.has(key) ? new[key].short : "No warning any more") : (name, "\(key): \(old[key].short) → \(new[key].short)")
        }
    }
}

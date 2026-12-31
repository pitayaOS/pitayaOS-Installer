import Foundation

/// One thing that the user can choose for a board. The options page draws itself from these, so a new option needs no new view.
nonisolated struct BoardOption: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case toggle(default: Bool)
        case choice([Choice], default: String)
        /// A number of up to `maxDigits` hexadecimal digits. Empty stands for `placeholder`.
        case hex(maxDigits: Int, placeholder: String)
    }

    struct Choice: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        var detail: String?
        /// False for one that is planned: it is shown, but can't be chosen.
        var isAvailable = true
    }

    /// The option can only be used while another one does not have a certain value.
    struct Conflict: Hashable, Sendable {
        let option: String
        /// The other option's value, as the lists write it.
        let value: String
        let reason: String
    }

    let id: String
    let title: String
    let detail: String
    let kind: Kind
    var conflicts: [Conflict] = []
    /// False for one that is planned: it is shown, but can't be changed.
    var isAvailable = true

    var defaultValue: OptionValue {
        switch kind {
        case .toggle(let value): .toggle(value)
        case .choice(_, let value): .choice(value)
        case .hex: .text("")
        }
    }

    /// The value that the option has when it cannot be used.
    private var neutralValue: OptionValue {
        if case .toggle = kind { .toggle(false) } else { defaultValue }
    }

    func value(in values: OptionValues, of board: Board) -> OptionValue {
        if !isAvailable || conflictReason(in: values, of: board) != nil { return neutralValue }
        guard let stored = values[id], fits(stored) else { return defaultValue }
        return stored
    }

    func conflictReason(in values: OptionValues, of board: Board) -> String? {
        conflicts.first { conflict in
            // Only of the options before this one: two that exclude each other would ask each other for ever
            guard let mine = board.options.firstIndex(where: { $0.id == id }), let other = board.options[..<mine].first(where: { $0.id == conflict.option }) else { return false }
            return other.value(in: values, of: board).word == conflict.value
        }?.reason
    }

    /// What is wrong with a value that the user typed, or nil.
    func problem(with value: OptionValue) -> String? {
        guard case .hex(let maxDigits, _) = kind, case .text(let text) = value, !text.isEmpty else { return nil }
        let digits = Self.hexDigits(text)
        if digits.isEmpty || !digits.allSatisfy(\.isASCIIHexDigit) { return "Use only the digits 0–9 and A–F." }
        if digits.count > maxDigits { return "Use at most \(maxDigits) digits." }
        if digits.allSatisfy({ $0 == "0" }) { return "The number can’t be 0." }
        return nil
    }

    /// The value in words, for the summary.
    func describe(_ value: OptionValue) -> String {
        switch (kind, value) {
        case (.toggle, .toggle(let on)): on ? "On" : "Off"
        case (.choice(let choices, _), .choice(let id)): choices.first { $0.id == id }?.title ?? id
        case (.hex(_, let placeholder), .text(let text)): text.isEmpty ? placeholder : "0x" + Self.hexDigits(text).uppercased()
        default: ""
        }
    }

    /// The same option belongs to several boards, which may not offer the same choices.
    private func fits(_ value: OptionValue) -> Bool {
        switch (kind, value) {
        case (.toggle, .toggle), (.hex, .text): true
        case (.choice(let choices, _), .choice(let id)): choices.contains { $0.id == id && $0.isAvailable }
        default: false
        }
    }

    private static func hexDigits(_ text: String) -> String {
        text.lowercased().hasPrefix("0x") ? String(text.dropFirst(2)) : text
    }
}

nonisolated extension BoardOption {
    init(_ option: BoardFile.Option) {
        let kind: Kind = switch option.type {
        case .toggle: .toggle(default: option.default == "on")
        case .choice: .choice((option.values ?? []).map { Choice(id: $0.value, title: $0.title, detail: $0.detail, isAvailable: $0.status != .planned && $0.status != .untested) }, default: option.default)
        case .hex: .hex(maxDigits: option.maxDigits ?? 16, placeholder: "Automatic")
        }
        self.init(id: option.id, title: option.title, detail: option.detail ?? "", kind: kind, conflicts: (option.conflicts ?? []).map {
            Conflict(option: $0.option, value: $0.value, reason: $0.reason)
        }, isAvailable: option.status != .planned && option.status != .untested)
    }

    /// The description, with that of the chosen value.
    func detail(for value: OptionValue) -> String {
        guard case .choice(let choices, _) = kind, case .choice(let id) = value, let more = choices.first(where: { $0.id == id })?.detail else { return detail }
        return more
    }
}

nonisolated enum OptionValue: Hashable, Codable, Sendable {
    case toggle(Bool)
    case choice(String)
    case text(String)

    /// As the lists write it.
    var word: String {
        switch self {
        case .toggle(let on): on ? "on" : "off"
        case .choice(let text), .text(let text): text
        }
    }
}

/// What the user chose, by the option's `id`. Kept when another board is selected.
typealias OptionValues = [String: OptionValue]

private extension Character {
    nonisolated var isASCIIHexDigit: Bool { isASCII && isHexDigit }
}

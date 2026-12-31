import Foundation

/// Any JSON, to be added up and compared before it is read as something.
nonisolated enum JSON: Hashable, Sendable, Codable {
    case null, bool(Bool), number(Double), text(String), list([JSON]), object([String: JSON])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .text(value) }
        else if let value = try? container.decode([JSON].self) { self = .list(value) }
        else { self = .object(try container.decode([String: JSON].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        // 26 and not 26.0: a whole number has to stay one
        case .number(let value): if let whole = Int64(exactly: value) { try container.encode(whole) } else { try container.encode(value) }
        case .text(let value): try container.encode(value)
        case .list(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    subscript(_ key: String) -> JSON { object[key] ?? .null }
    func has(_ key: String) -> Bool { object[key] != nil }

    var object: [String: JSON] { if case .object(let value) = self { value } else { [:] } }
    var list: [JSON] { if case .list(let value) = self { value } else { [] } }
    /// Empty for everything that isn't text.
    var text: String { if case .text(let value) = self { value } else { "" } }
    var strings: [String] { list.map(\.text) }
    /// All names and all texts in it.
    var texts: [String] {
        switch self {
        case .text(let value): [value]
        case .list(let value): value.flatMap(\.texts)
        case .object(let value): value.flatMap { [$0.key] + $0.value.texts }
        case .null, .bool, .number: []
        }
    }
    var isBool: Bool { if case .bool = self { true } else { false } }
    var whole: Int64? { if case .number(let value) = self { Int64(exactly: value) } else { nil } }

    func read<Value: Decodable>(as type: Value.Type = Value.self) throws -> Value { try JSONDecoder().decode(type, from: JSONEncoder().encode(self)) }

    /// In one line, for people.
    var short: String {
        switch self {
        case .null: "nothing"
        case .bool(let value): value ? "yes" : "no"
        case .number(let value): Int64(exactly: value).map(String.init) ?? String(value)
        case .text(let value): value
        case .list(let value): value.map(\.short).joined(separator: ", ")
        case .object(let value): value.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.short)" }.joined(separator: ", ")
        }
    }
}

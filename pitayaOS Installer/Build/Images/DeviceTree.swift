import Foundation

/// Apple's device tree, the kernel's description of the machine: nodes with properties and further nodes, as the binary form has them.
nonisolated struct DeviceTree: Hashable, Sendable {
    struct Property: Hashable, Sendable {
        let name: String
        var value: Data
        /// The value only says what a loader should put there. Ours fills in rooms of the right size instead, so none may be left.
        var isPlaceholder = false
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    var properties: [Property]
    var children: [DeviceTree] = []

    /// A new node. Its name is a property, too, and comes first.
    init(name: String, _ properties: [(name: String, value: Data)] = []) {
        self.properties = [Property(name: "name", value: Data(name.utf8) + [0])] + properties.map { Property(name: $0.name, value: $0.value) }
    }

    var name: String { text("name") ?? "" }
    /// What macOS calls the machine. Only the uppermost node has it.
    var model: String? { text("model") }

    private func text(_ property: String) -> String? { self[property].map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }

    subscript(property: String) -> Data? { properties.first { $0.name == property }?.value }

    // MARK: Reading and writing

    private static let nameSize = 32, placeholder: UInt32 = 0x8000_0000
    /// Real trees are six deep. Without a limit, a damaged one could use up the memory that calls have.
    private static let deepest = 32

    init(_ data: Data) throws {
        var at = 0
        self = try Self.node(in: Data(data), &at, depth: 0)
        guard at == data.count else { throw Failure(errorDescription: "The device tree is damaged: something follows behind its end.") }
    }

    private init(properties: [Property], children: [DeviceTree]) { (self.properties, self.children) = (properties, children) }

    private static func node(in data: Data, _ at: inout Int, depth: Int) throws -> DeviceTree {
        func take(_ size: Int) throws -> Data {
            guard size <= data.count - at else { throw Failure(errorDescription: "The device tree is damaged: it ends too early.") }
            defer { at += size }
            return data.subdata(in: at..<at + size)
        }
        guard depth < deepest else { throw Failure(errorDescription: "The device tree is damaged: its nodes are too deep.") }
        let counts = try take(8), propertyCount = counts.read(UInt32.self, at: 0), childCount = counts.read(UInt32.self, at: 4)
        var properties: [Property] = [], children: [DeviceTree] = []
        for _ in 0..<propertyCount {
            let name = try take(nameSize).prefix { $0 != 0 }, length = try take(4).read(UInt32.self, at: 0), size = Int(length & ~placeholder)
            guard !name.isEmpty, name.count < nameSize, let name = String(validating: name, as: UTF8.self) else { throw Failure(errorDescription: "The device tree is damaged: a property has no name.") }
            properties.append(Property(name: name, value: try take(size), isPlaceholder: length & placeholder != 0))
            _ = try take(-size & 3)
        }
        for _ in 0..<childCount { children.append(try node(in: data, &at, depth: depth + 1)) }
        return DeviceTree(properties: properties, children: children)
    }

    func contents() throws -> Data {
        var data = Data()
        try write(to: &data)
        return data
    }

    private func write(to data: inout Data) throws {
        func append(_ number: Int) { withUnsafeBytes(of: UInt32(number)) { data.append(contentsOf: $0) } }
        append(properties.count)
        append(children.count)
        for property in properties {
            guard !property.isPlaceholder else { throw Failure(errorDescription: "The device tree isn’t complete: “\(property.name)” of “\(name)” has no value yet.") }
            guard !property.name.isEmpty, property.name.utf8.count < Self.nameSize, property.value.count < Int(Self.placeholder) else { throw Failure(errorDescription: "The property “\(property.name)” doesn’t fit into a device tree.") }
            data.append(Data(property.name.utf8) + Data(count: Self.nameSize - property.name.utf8.count))
            append(property.value.count)
            data.append(property.value + Data(count: -property.value.count & 3))
        }
        for child in children { try child.write(to: &data) }
    }

    // MARK: Changing

    /// The node at a path such as arm-io/rp1. An empty path is this node.
    func node(_ path: String) -> DeviceTree? {
        path.split(separator: "/").reduce(self) { node, name in node?.children.first { $0.name == name } }
    }

    mutating func change(_ path: String, _ work: (inout DeviceTree) throws -> Void) throws {
        try change(path.split(separator: "/")[...], of: path, work)
    }

    private mutating func change(_ rest: ArraySlice<Substring>, of path: String, _ work: (inout DeviceTree) throws -> Void) throws {
        guard let next = rest.first else { return try work(&self) }
        guard let index = children.firstIndex(where: { $0.name == next }) else { throw Failure(errorDescription: "The device tree has no node “\(path)”.") }
        try children[index].change(rest.dropFirst(), of: path, work)
    }

    /// Replaces the value where the property stands. A new one comes behind or in front of another, or else at the end.
    mutating func set(_ property: String, _ value: Data, after: String? = nil, before: String? = nil) {
        func place(_ name: String?) -> Int? { name.flatMap { name in properties.firstIndex { $0.name == name } } }
        let new = Property(name: property, value: value)
        if let index = place(property) { properties[index] = new } else { properties.insert(new, at: place(after).map { $0 + 1 } ?? place(before) ?? properties.count) }
    }

    mutating func remove(_ property: String) { properties.removeAll { $0.name == property } }

    /// Nothing happens if there is no such node.
    mutating func removeNode(_ path: String) {
        let names = path.split(separator: "/")
        try? change(names.dropLast().joined(separator: "/")) { $0.children.removeAll { $0.name == names.last.map(String.init) } }
    }

    /// Every property of this node and all below it, with its path.
    var everything: [(path: String, property: Property)] {
        properties.map { ($0.name, $0) } + children.flatMap { child in child.everything.map { ("\(child.name)/\($0.path)", $0.property) } }
    }
}

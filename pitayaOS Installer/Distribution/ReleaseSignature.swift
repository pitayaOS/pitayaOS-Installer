import CryptoKit
import Foundation

/// The signature of a release, as `ssh-keygen -Y sign` writes it (OpenSSH's PROTOCOL.sshsig). Just one form is accepted: Ed25519 over SHA-512, for this one purpose, by a key of the list below.
nonisolated enum ReleaseSignature {
    /// The public halves, as they stand in a file of ssh. The private one isn’t in this repository.
    /// A LIST: an app keeps the keys that it was made with. Whoever changes the key adds the new one here, and signs with the old one until nobody has an app without the new.
    static let keys = ["AAAAC3NzaC1lZDI1NTE5AAAAIOWp6/AeiAithSwVY/GLq8rVYCsxXW7WaGbXVIqzwAkx"]
    static let purpose = "pitayaos-release"

    enum Problem: Error, Equatable {
        /// No such signature at all.
        case unreadable
        /// By a key that this app doesn't know.
        case strangeKey
        /// It is for another file or purpose, or was made up.
        case wrong
    }

    /// Returns if one of the keys has signed just these bytes.
    static func check(_ signature: Data, of file: Data, keys: [String] = keys) throws(Problem) {
        guard var blob = Reader(armored: signature), blob.take(6) == Data("SSHSIG".utf8), blob.number() == 1, let key = blob.text(), let purpose = blob.text(), let reserved = blob.text(), let hash = blob.text(), let sealed = blob.text(), blob.isAtEnd else { throw .unreadable }
        guard keys.contains(where: { Data(base64Encoded: $0) == key }) else { throw .strangeKey }
        guard purpose == Data(Self.purpose.utf8), reserved.isEmpty, hash == Data("sha512".utf8) else { throw .wrong }
        guard let own = part(of: key, 32), let seal = part(of: sealed, 64), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: own) else { throw .wrong }
        guard publicKey.isValidSignature(seal, for: message(for: file)) else { throw .wrong }
    }

    /// What is really signed: the purpose and the file's sum.
    static func message(for file: Data) -> Data {
        Data("SSHSIG".utf8) + [Data(purpose.utf8), Data(), Data("sha512".utf8), Data(SHA512.hash(data: file))].map(framed).reduce(Data(), +)
    }

    /// With its length in front, as ssh writes everything.
    static func framed(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }

    /// A key or a signature behind the name of its kind.
    private static func part(of data: Data, _ size: Int) -> Data? {
        var reader = Reader(data)
        guard reader.text() == Data("ssh-ed25519".utf8), let part = reader.text(), part.count == size, reader.isAtEnd else { return nil }
        return part
    }

    private struct Reader {
        private var rest: Data
        init(_ data: Data) { rest = data }

        init?(armored: Data) {
            guard armored.count < 4096, let text = String(data: armored, encoding: .ascii) else { return nil }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.last == "" { lines.removeLast() }
            guard lines.count > 2, lines.first == "-----BEGIN SSH SIGNATURE-----", lines.last == "-----END SSH SIGNATURE-----", let data = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { return nil }
            rest = data
        }

        var isAtEnd: Bool { rest.isEmpty }

        mutating func take(_ count: Int) -> Data? {
            guard rest.count >= count else { return nil }
            defer { rest = Data(rest.dropFirst(count)) }
            return Data(rest.prefix(count))
        }

        mutating func number() -> Int? { take(4).map { $0.reduce(0) { $0 << 8 | Int($1) } } }
        mutating func text() -> Data? { number().flatMap { take($0) } }
    }
}

/// SIGNED.json: the number of a release and the sums of all its lists.
nonisolated struct SignedList: Decodable, Sendable {
    /// Goes up with each release, and no number is used twice.
    let number: Int
    let release: String
    /// The day of the signature, such as 2027-01-05.
    let date: String
    /// The SHA-256 of each list, by its place.
    let files: [String: String]

    static let name = "SIGNED.json", signature = "SIGNED.json.sig"

    var isWellFormed: Bool {
        number > 0 && release.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil && date.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil && files.values.allSatisfy { $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }
    }

    func names(_ data: Data, as name: String) -> Bool { files[name] == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

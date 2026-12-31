import CryptoKit
import Foundation
import Security

/// A list of our own programs for the kernel (a trust cache, version 2). macOS then checks every program's signature as on a Mac, and takes these although Apple hasn't signed them.
/// What is on it counts as Apple's own: so as few as possible, each by the fingerprint of exactly the file that is packed. A file that is changed later is not on it.
nonisolated enum TrustedList {
    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The list of trusted programs couldn’t be made: \(what)" }
    }

    /// planckBoot has 4096 bytes for it: `OWN_ROOM` in fetch.c.
    static let room = 0x1000, most = (room - header) / row
    private static let header = 24, row = 24

    /// - Parameter items: bundles or single programs, signed, as they will lie on the drive. All programs in a bundle are taken, for each kind of processor.
    static func make(of items: [URL]) throws -> Data {
        let found = try Set(items.flatMap(fingerprints)).sorted { $0.lexicographicallyPrecedes($1) }
        guard !found.isEmpty else { throw Failure(what: "there is no program in it.") }
        guard found.count <= most else { throw Failure(what: "\(found.count) programs are too many. It has room for \(most).") }
        // Behind each: 2, the kind of fingerprint (SHA-256), then no flags and no class of start rules
        let rows = found.reduce(into: Data()) { $0 += $1 + [2, 0, 0, 0] }
        func number(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        // The same programs always give the same list
        return number(2) + SHA256.hash(data: rows).prefix(16) + number(found.count) + rows
    }

    /// As strict as the kernel, which stops the start over a wrong one.
    static func isRight(_ list: Data) -> Bool {
        let list = Data(list)
        guard list.count > header, list.count <= room, list.read(UInt32.self, at: 0).littleEndian == 2, header + row * Int(list.read(UInt32.self, at: 20).littleEndian) == list.count else { return false }
        let rows = stride(from: header, to: list.count, by: row).map { list[$0..<$0 + row] }
        return rows.allSatisfy { Array($0.suffix(4)) == [2, 0, 0, 0] } && zip(rows, rows.dropFirst()).allSatisfy { $0.prefix(20).lexicographicallyPrecedes($1.prefix(20)) }
    }

    /// The fingerprint of a program is that of its code directory (cdhash), 20 bytes.
    static func fingerprints(of item: URL) throws -> [Data] {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isFolder) else { throw Failure(what: "“\(item.lastPathComponent)” isn’t there.") }
        let files = isFolder.boolValue ? (FileManager.default.enumerator(at: item, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])?.allObjects as? [URL] ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true } : [item]
        return try files.flatMap { file in try processors(of: file).map { try fingerprint(of: file, type: $0, subtype: $1) } }
    }

    private static func fingerprint(of file: URL, type: Int32, subtype: Int32) throws -> Data {
        let bad = Failure(what: "“\(file.lastPathComponent)” has no valid signature with SHA-256.")
        var code: SecStaticCode?, info: CFDictionary?
        let attributes = [kSecCodeAttributeArchitecture: type, kSecCodeAttributeSubarchitecture: subtype] as CFDictionary
        guard SecStaticCodeCreateWithPathAndAttributes(file as CFURL, [], attributes, &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess, let info = info as? [CFString: Any],
              info[kSecCodeInfoDigestAlgorithm] as? Int == 2, let hash = info[kSecCodeInfoUnique] as? Data, hash.count == 20 else { throw bad }
        return hash
    }

    /// The kinds of processor that a Mach-O file is for. None: it is no program.
    private static func processors(of file: URL) throws -> [(Int32, Int32)] {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count >= 32 else { return [] }
        func big(_ at: Int) -> UInt32 { data.read(UInt32.self, at: at).bigEndian }
        switch big(0) {
        case 0xCFFA_EDFE: return [(Int32(bitPattern: big(4).byteSwapped), Int32(bitPattern: big(8).byteSwapped))]
        case 0xCAFE_BABE:
            let count = Int(big(4))
            // Java's files begin with the same number
            guard (1...16).contains(count), data.count >= 8 + 20 * count else { return [] }
            return (0..<count).map { (Int32(bitPattern: big(8 + 20 * $0)), Int32(bitPattern: big(12 + 20 * $0))) }
        default: return []
        }
    }
}

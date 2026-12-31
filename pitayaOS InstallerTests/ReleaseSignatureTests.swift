import CryptoKit
import Foundation
import Testing
@testable import pitayaOS_Installer

/// Signs as `ssh-keygen -Y sign` does, or almost.
nonisolated struct TestSigner: Sendable {
    static let ours = TestSigner()
    let key = Curve25519.Signing.PrivateKey()

    private static func framed(_ data: Data) -> Data { Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: data.count >> $0) }) + data }
    private static func framed(_ text: String) -> Data { framed(Data(text.utf8)) }

    var blob: Data { Self.framed("ssh-ed25519") + Self.framed(key.publicKey.rawRepresentation) }
    var line: String { blob.base64EncodedString() }

    func sign(_ file: Data, version: UInt8 = 1, purpose: String = "pitayaos-release", reserved: String = "", hash: String = "sha512", kind: String = "ssh-ed25519", key other: Data? = nil, more: Data = Data(), cut: Int = 0) -> Data {
        let sum = hash == "sha256" ? Data(SHA256.hash(data: file)) : Data(SHA512.hash(data: file)), frame = Self.framed(purpose) + Self.framed(reserved) + Self.framed(hash)
        let seal = try! key.signature(for: Data("SSHSIG".utf8) + frame + Self.framed(sum))
        let whole = Data("SSHSIG".utf8) + Data([0, 0, 0, version]) + Self.framed(other ?? blob) + frame + Self.framed(Self.framed(kind) + Self.framed(seal)) + more
        return Self.armored(whole.dropLast(cut))
    }

    static func armored(_ blob: Data) -> Data {
        Data("-----BEGIN SSH SIGNATURE-----\n\(blob.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))\n-----END SSH SIGNATURE-----\n".utf8)
    }
}

struct ReleaseSignatureTests {
    private let file = Data("a file for the test\n".utf8), signer = TestSigner()

    private func problem(_ signature: Data, of file: Data? = nil, keys: [String]? = nil) -> ReleaseSignature.Problem? {
        do { try ReleaseSignature.check(signature, of: file ?? self.file, keys: keys ?? [signer.line]); return nil } catch { return error }
    }

    /// Made with OpenSSH 10.7 and a key that was thrown away.
    private static let real = (key: "AAAAC3NzaC1lZDI1NTE5AAAAIB4slKSoL22dh8Kll8DLU313RGbMbT5DNVSD6GubScoZ", text: """
-----BEGIN SSH SIGNATURE-----
U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgHiyUpKgvbZ2HwqWXwMtTfXdEZs
xtPkM1VIPoa5tJyhkAAAAQcGl0YXlhb3MtcmVsZWFzZQAAAAAAAAAGc2hhNTEyAAAAUwAA
AAtzc2gtZWQyNTUxOQAAAEAD+wxZcXAY+FmMNVEB0dA/6j+t/J7qccM8NcBaVvY0x5M7OT
kuuRRQRJwbPMayVRxnZeimJvcIlra9U0aOeekD
-----END SSH SIGNATURE-----
""" + "\n")

    @Test func whatOpenSSHSignsIsRight() {
        let signature = Data(Self.real.text.utf8)
        #expect(problem(signature, keys: [Self.real.key]) == nil && problem(signature, keys: [signer.line, Self.real.key]) == nil)
        #expect(problem(signature, of: file + Data([0]), keys: [Self.real.key]) == .wrong && problem(signature) == .strangeKey && problem(signature, keys: ReleaseSignature.keys) == .strangeKey)
    }

    @Test func onlyJustThisFormIsRight() throws {
        #expect(problem(signer.sign(file)) == nil)
        #expect(problem(signer.sign(Data("another file".utf8))) == .wrong)
        #expect(problem(signer.sign(file, purpose: "file")) == .wrong && problem(signer.sign(file, purpose: "")) == .wrong && problem(signer.sign(file, purpose: "pitayaos-release\0")) == .wrong)
        #expect(problem(signer.sign(file, reserved: "x")) == .wrong && problem(signer.sign(file, hash: "sha256")) == .wrong && problem(signer.sign(file, kind: "ssh-rsa")) == .wrong)
        #expect(problem(signer.sign(file, version: 2)) == .unreadable && problem(signer.sign(file, more: Data([0]))) == .unreadable)
        // Another key, and another key that says it is ours
        #expect(problem(TestSigner().sign(file)) == .strangeKey && problem(TestSigner().sign(file, key: signer.blob)) == .wrong)
        #expect(problem(signer.sign(file), keys: []) == .strangeKey)
        // Cut off anywhere, and one bit changed anywhere
        let text = String(decoding: signer.sign(file), as: UTF8.self), blob = try #require(Data(base64Encoded: text.split(separator: "\n").dropFirst().dropLast().joined()))
        for cut in 1...blob.count { #expect(problem(signer.sign(file, cut: cut)) == .unreadable, "\(cut)") }
        for at in blob.indices {
            var changed = blob
            changed[at] ^= 1
            #expect(problem(TestSigner.armored(changed)) != nil, "\(at)")
        }
        // A length that points far behind the end
        var long = blob
        long.replaceSubrange(10..<14, with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(problem(TestSigner.armored(long)) == .unreadable)
        for other in ["", "\n", "-----BEGIN SSH SIGNATURE-----\n-----END SSH SIGNATURE-----\n", "x" + text, text + "x", text + "\n", text + text, text.replacingOccurrences(of: "\n", with: "\r\n"), text.replacingOccurrences(of: "SSH", with: "PGP"), String(repeating: "A", count: 5000)] {
            #expect(problem(Data(other.utf8)) == .unreadable, "\(other.prefix(40))")
        }
    }

    /// A key that can't be read would lock everybody out, and only at the first release.
    @Test func theAppsKeysAreKeys() throws {
        #expect(!ReleaseSignature.keys.isEmpty && Set(ReleaseSignature.keys).count == ReleaseSignature.keys.count)
        for key in ReleaseSignature.keys {
            let blob = try #require(Data(base64Encoded: key))
            #expect(blob.count == 51 && blob.prefix(19) == ReleaseSignature.framed(Data("ssh-ed25519".utf8)) + Data([0, 0, 0, 32]))
            _ = try Curve25519.Signing.PublicKey(rawRepresentation: blob.suffix(32))
        }
        #expect(SHA256.hash(data: try #require(Data(base64Encoded: ReleaseSignature.keys[0]))).withUnsafeBytes { Data($0).base64EncodedString() } == "x3t/DkyI4fH98c2g7rKfR7zAO6HmeIf1ulBa9EVGO/8=")
    }

    /// Once there is a release, the number of the last one decides what is older.
    @Test func theAppsOwnListsComeAfterTheirSignature() throws {
        let place = Distribution.bundled.appending(path: SignedList.name)
        guard let data = try? Data(contentsOf: place) else { return }
        try ReleaseSignature.check(Data(contentsOf: Distribution.bundled.appending(path: SignedList.signature)), of: data)
        let signed = try JSONDecoder().decode(SignedList.self, from: data)
        // They may have been changed since, but not under an older name
        let own = try Distribution.load(from: Distribution.bundled).release
        #expect(signed.isWellFormed && !Distribution.isOlder(own, than: signed.release))
    }
}

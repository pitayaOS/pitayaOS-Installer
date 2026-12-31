import CryptoKit
import Foundation

nonisolated enum SHA256Text {
    /// SHA-256 as 64 letters.
    static func of(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

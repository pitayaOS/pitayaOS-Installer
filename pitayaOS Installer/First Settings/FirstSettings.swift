import CommonCrypto
import Foundation

/// What the new macOS on the Raspberry Pi gets set by itself, after Apple's setup has made the first account. Everything is optional, and only the Wi-Fi network's key is a secret: a public key for SSH may be seen.
nonisolated struct FirstSettings: Hashable, Sendable {
    enum RemoteLogin: String, CaseIterable, Sendable {
        case off, password, key

        var title: String {
            switch self {
            case .off: "Off"
            case .password: "With password"
            case .key: "Only with a key"
            }
        }
    }

    /// Empty: macOS chooses one.
    var computerName = ""
    var remoteLogin = RemoteLogin.off
    /// The line of a file such as id_ed25519.pub.
    var publicKey = ""
    var screenSharing = false
    /// Such as "Europe/Berlin". Empty: Apple's setup finds it.
    var timeZone = ""
    /// Empty: no network.
    var wifiName = ""
    /// As it was typed. It stays in this app: what goes onto the drive is `wifiFile`.
    var wifiPassword = ""
    var isWPA3Only = false

    var isEmpty: Bool { list.isEmpty }

    private var name: String { computerName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var key: String { publicKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The name in the network, made of the computer's: "Kitchen-Pi" for "Kitchen Pi". Empty if there is nothing in it that a network takes.
    var hostName: String {
        let plain = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).filter { !"'’‘".contains($0) }
        let words = plain.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return String(words.prefix(63)).trimmingCharacters(in: ["-"])
    }

    var withoutWiFi: FirstSettings {
        var other = self
        (other.wifiName, other.wifiPassword, other.isWPA3Only) = ("", "", false)
        return other
    }

    /// In a sentence for the user, or nil if all is right.
    var problem: String? {
        if !name.isEmpty {
            if name.utf8.count > 63 { return "This name is too long." }
            if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "The name has to be one line of text." }
            // macOS's own program for it would take the name for one of its options
            if name.hasPrefix("-") { return "The name can’t begin with a hyphen." }
            if hostName.isEmpty { return "The name needs a letter from A to Z or a digit, for the network." }
        }
        if !timeZone.isEmpty, timeZone.wholeMatch(of: /[A-Za-z0-9_+-]+(\/[A-Za-z0-9_+-]+)*/) == nil { return "macOS doesn’t know this time zone." }
        return (remoteLogin == .key ? Self.problem(ofKey: key) : nil) ?? wifiProblem
    }

    private var wifiProblem: String? {
        if wifiName.isEmpty { return wifiPassword.isEmpty ? nil : "The Wi-Fi password needs the name of its network." }
        if wifiName.utf8.count > 32 { return "The name of a Wi-Fi network has 32 bytes at most." }
        if wifiName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "The name of the Wi-Fi network has to be one line of text." }
        guard !wifiPassword.isEmpty else { return isWPA3Only ? "A network with WPA3 has a password." : nil }
        guard (8...63).contains(wifiPassword.utf8.count), wifiPassword.utf8.allSatisfy({ (32...126).contains($0) }) else { return "A Wi-Fi password has 8 to 63 plain letters, digits and signs." }
        return nil
    }

    /// What the script for Wi-Fi reads: the network's name, and in the next line its key, or nothing for an open network. Nil without a network.
    /// The key is made of name and password, and opens this network only. With WPA3 alone there is no such key, so there the password has to travel.
    var wifiFile: Data? {
        guard !wifiName.isEmpty, wifiProblem == nil else { return nil }
        return Data("\(wifiName)\n\(wifiPassword.isEmpty || isWPA3Only ? wifiPassword : Self.wifiKey(name: wifiName, password: wifiPassword))\n".utf8)
    }

    /// As IEEE 802.11 wants it: PBKDF2 with HMAC-SHA1, 4096 rounds, 256 bits.
    static func wifiKey(name: String, password: String) -> String {
        var key = [UInt8](repeating: 0, count: 32)
        let salt = Array(name.utf8), result = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 4096, &key, key.count)
        precondition(result == kCCSuccess)
        return key.map { String(format: "%02x", $0) }.joined()
    }

    private static let keyKinds: Set = ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"]

    private static func problem(ofKey key: String) -> String? {
        if key.isEmpty { return "Paste your public key, or choose its file. It ends in “.pub”." }
        // It must never get onto the drive
        if key.contains("PRIVATE KEY") { return "This is a private key. Keep it secret, and use the file that ends in “.pub”." }
        let words = key.split(separator: " ", maxSplits: 2)
        guard !key.contains(where: \.isNewline), !key.contains("\t"), words.count >= 2, keyKinds.contains(String(words[0])), let data = Data(base64Encoded: String(words[1])), data.count > 40 else { return "This isn’t a public key for SSH." }
        // The key says once more what kind it is, behind the length of that word
        let kind = Data(words[0].utf8), length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length == kind.count, data.dropFirst(4).prefix(length) == kind else { return "This key is damaged." }
        return nil
    }

    /// For the options and the summary.
    var summary: String {
        var parts = name.isEmpty ? [] : ["“\(name)”"]
        switch remoteLogin {
        case .off: break
        case .password: parts.append("SSH")
        case .key: parts.append("SSH with a key")
        }
        if screenSharing { parts.append("Screen Sharing") }
        if !timeZone.isEmpty { parts.append("time zone") }
        if !wifiName.isEmpty { parts.append("Wi-Fi “\(wifiName)”") }
        return parts.isEmpty ? Self.offersWiFi ? "Name, SSH, Screen Sharing (VNC) and Wi-Fi" : "Computer name, SSH and Screen Sharing (VNC)" : parts.joined(separator: ", ")
    }

    // MARK: On the drive

    static let folder = "Library/Application Support/pitayaOS/First Settings", label = "io.xcr.pitayaOS.first-settings"
    static let listPlace = "\(folder)/list", scriptPlace = "\(folder)/first-settings.sh", launchdPlace = "Library/LaunchDaemons/\(label).plist"
    static var script: URL? { Bundle.main.url(forResource: "first-settings", withExtension: "sh") }
    /// InfineonCYW43455's script that gives macOS a network without anybody at the screen.
    static let wifiScriptPlace = "\(folder)/join-wifi.sh"
    static var wifiScript: URL? { Bundle.main.url(forResource: "join-wifi", withExtension: "sh") }
    static var offersWiFi: Bool { wifiScript != nil }
    /// On FIRMWARE, beside the setup package. Not in it: the package stays there for a reinstallation, and this file goes away once the board has taken it.
    static let wifiPath = "pitaya-setup/wifi"

    /// One setting in each line, with a tab behind its name. The script reads it as text, so nothing in it can become a command.
    var list: String {
        var lines: [[String]] = []
        if !name.isEmpty { lines += [["name", name], ["host", hostName]] }
        if remoteLogin != .off { lines.append(["ssh", remoteLogin.rawValue]) }
        if remoteLogin == .key { lines.append(["key", key]) }
        if screenSharing { lines.append(["screen", "on"]) }
        if !timeZone.isEmpty { lines.append(["zone", timeZone]) }
        // Only that there is one: this file isn't secret
        if !wifiName.isEmpty { lines.append(["wifi", "on"]) }
        return lines.map { $0.joined(separator: "\t") + "\n" }.joined()
    }

    static func launchdFile() throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["Label": label, "ProgramArguments": ["/bin/bash", "/\(scriptPlace)"], "RunAtLoad": true] as [String: Any], format: .xml, options: 0)
    }
}

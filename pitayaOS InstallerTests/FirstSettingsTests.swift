import Foundation
import Testing
@testable import pitayaOS_Installer

/// What is set on the board by itself, up to the script that does it there: here on a folder that stands for the drive, with stand-ins for macOS's programs.
struct FirstSettingsTests {
    private static let key = "ssh-ed25519 " + (Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(1...32)).base64EncodedString()

    // MARK: What is typed

    @Test(arguments: [("Kitchen Pi", "Kitchen-Pi"), ("Kim’s Raspberry Pi", "Kims-Raspberry-Pi"), ("  Küche 2  ", "Kuche-2"), ("a_b-", "a-b"), ("Pi", "Pi")])
    func nameForTheNetwork(name: String, host: String) {
        let settings = FirstSettings(computerName: name)
        #expect(settings.hostName == host && settings.problem == nil)
    }

    @Test func namesThatDoNotGo() {
        for name in ["台所", "!!!", "-a", String(repeating: "a", count: 64), "a\tb", "a\nssh\tpassword"] { #expect(FirstSettings(computerName: name).problem != nil, "\(name)") }
        #expect(FirstSettings().problem == nil && FirstSettings(computerName: "   ").problem == nil && FirstSettings(computerName: "   ").list.isEmpty)
        #expect(FirstSettings(computerName: String(repeating: "a", count: 62) + "-").hostName.count == 62)
    }

    @Test func timeZones() {
        for name in ["Europe/Berlin", "America/Argentina/Buenos_Aires", "Etc/GMT+5", "UTC", TimeZone.current.identifier] { #expect(FirstSettings(timeZone: name).problem == nil && FirstSettings(timeZone: name).list == "zone\t\(name)\n", "\(name)") }
        for name in ["/etc/passwd", "../../x", "a//b", "a b", "a\tb", "a/"] { #expect(FirstSettings(timeZone: name).problem != nil, "\(name)") }
    }

    @Test func onlyAPublicKeyIsTaken() {
        func problem(_ key: String) -> String? { FirstSettings(remoteLogin: .key, publicKey: key).problem }
        #expect(problem(Self.key) == nil && problem(Self.key + " me@my mac\n") == nil)
        #expect(problem("")?.contains(".pub") == true && problem("-----BEGIN OPENSSH PRIVATE KEY-----\nabc")?.contains("private key") == true)
        for wrong in ["hello", "ssh-ed25519", "ssh-ed25519 AAAA", Self.key.replacing("ssh-ed25519", with: "ssh-rsa"), Self.key + "\n" + Self.key, "command=\"x\" " + Self.key, Self.key + "\tx"] { #expect(problem(wrong) != nil, "\(wrong)") }
        // One that isn't used is nobody's business, and doesn't get onto the drive
        #expect(FirstSettings(remoteLogin: .password, publicKey: "hello").problem == nil && !FirstSettings(remoteLogin: .password, publicKey: Self.key).list.contains("ssh-ed25519"))
    }

    @Test func nothingChosenIsNothing() {
        #expect(FirstSettings().isEmpty && FirstSettings(publicKey: Self.key).isEmpty && FirstSettings().list.isEmpty)
        #expect(!FirstSettings(computerName: "a").isEmpty && !FirstSettings(remoteLogin: .password).isEmpty && !FirstSettings(remoteLogin: .key).isEmpty && !FirstSettings(screenSharing: true).isEmpty)
        #expect(FirstSettings(computerName: "Kitchen Pi", remoteLogin: .key, publicKey: Self.key, screenSharing: true).list == "name\tKitchen Pi\nhost\tKitchen-Pi\nssh\tkey\nkey\t\(Self.key)\nscreen\ton\n")
    }

    /// The two examples of IEEE 802.11i, annex H.4.
    @Test(arguments: [("IEEE", "password", "f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e"), ("ThisIsASSID", "ThisIsAPassword", "0dc0d6eb90555ed6419756b9a15ec3e3209b63df707dd508d14581f8982721af")])
    func keyOfANetwork(name: String, password: String, key: String) {
        var settings = FirstSettings(wifiName: name, wifiPassword: password)
        #expect(settings.wifiFile == Data("\(name)\n\(key)\n".utf8) && settings.problem == nil && settings.list == "wifi\ton\n")
        settings.isWPA3Only = true
        #expect(settings.wifiFile == Data("\(name)\n\(password)\n".utf8))
    }

    @Test func networksThatDoNotGo() {
        #expect(FirstSettings(wifiName: "Café 台所", wifiPassword: "12345678").problem == nil && FirstSettings(wifiName: "Open").wifiFile == Data("Open\n\n".utf8))
        for (name, password, only) in [("", "12345678", false), ("a", "1234567", false), ("a", String(repeating: "1", count: 64), false), ("a", "pässword", false), ("a\nb", "12345678", false), (String(repeating: "a", count: 33), "", false), ("a", "", true)] {
            let settings = FirstSettings(wifiName: name, wifiPassword: password, isWPA3Only: only)
            #expect(settings.problem != nil && settings.wifiFile == nil, "\(name) \(password)")
        }
    }

    // MARK: On the board

    private struct Drive {
        let root = URL.temporaryDirectory.appending(path: "first-settings-\(UUID().uuidString)")
        var home: URL { root.appending(path: "home") }

        func write(_ text: String, _ path: String, isProgram: Bool = false) throws {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
            if isProgram { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        }

        func text(_ path: String) -> String? { try? String(contentsOf: root.appending(path: path), encoding: .utf8) }
        func has(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appending(path: path).path) }

        /// What a setup package puts there, and the key beside it.
        func bring(_ settings: FirstSettings) throws {
            try write(settings.list, FirstSettings.listPlace)
            try write(String(contentsOf: #require(FirstSettings.script), encoding: .utf8), FirstSettings.scriptPlace)
            try write(String(decoding: FirstSettings.launchdFile(), as: UTF8.self), FirstSettings.launchdPlace)
            if let wifi = settings.wifiFile {
                try write(String(decoding: wifi, as: UTF8.self), "firmware/pitaya-setup/wifi")
                // It says what it was given, and ends as the test wants
                try write("#!/bin/bash\ncat \"$1\" > '\(root.path)/joined'; stat -f %Lp \"$1\" > '\(root.path)/rights'; exit \"$(cat '\(root.path)/join-ends' 2> /dev/null || echo 0)\"\n", FirstSettings.wifiScriptPlace)
            }
        }

        init(_ settings: FirstSettings) throws {
            for folder in ["private/var/log", "private/var/db", "etc/ssh/sshd_config.d", "home"] { try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
            try write("", "private/var/db/.AppleSetupDone")
            try bring(settings)
            // The drive: a partition that can't be read, FIRMWARE, and macOS's own
            func list(_ value: [String: Any]) throws -> String { String(decoding: try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0), as: UTF8.self) }
            try write(list(["APFSPhysicalStores": [["APFSPhysicalStore": "disk7s3"]]]), "info-root"); try write(list(["MountPoint": ""]), "info-part")
            try write(list(["AllDisksAndPartitions": [["Partitions": [["DeviceIdentifier": "disk7s1"], ["DeviceIdentifier": "disk7s2"], ["DeviceIdentifier": "disk7s3"]]]]]), "partitions")
            try write("#!/bin/bash\ncase \"$1 $3\" in 'info /') cat '\(root.path)/info-root';; info*) cat '\(root.path)/info-part';; 'list disk7') cat '\(root.path)/partitions';; *) exit 1;; esac\n", "bin/diskutil", isProgram: true)
            // A mounted volume is a link here
            try write("#!/bin/bash\n[ \"$3\" = /dev/disk7s2 ] || exit 1; rmdir \"$4\" && ln -s '\(root.path)/firmware' \"$4\"\n", "bin/mount_msdos", isProgram: true)
            try write("#!/bin/bash\n[ -L \"$1\" ] && rm \"$1\" && mkdir \"$1\"\n", "bin/umount", isProgram: true)
            try write("#!/bin/bash\nprintf 'Hardware Port: Ethernet\\nDevice: en0\\n\\nHardware Port: Wi-Fi\\nDevice: en1\\n'\n", "bin/networksetup", isProgram: true)
            try write("#!/bin/bash\n[ \"$2\" = en1 ] && cat '\(root.path)/address' 2> /dev/null\n", "bin/ipconfig", isProgram: true)
            // macOS's programs. Each writes down what it was asked; a file "no-<word>" makes it fail
            let said = "echo \"$(basename \"$0\") $*\" >> '\(root.path)/asked'; "
            try write("#!/bin/bash\n" + said + "[ ! -e '\(root.path)/no-'\"$2\" ] || exit 1\ncase $2 in do_ssh) echo 0 > '\(root.path)/ssh';; do_vnc) echo 0 > '\(root.path)/vnc';; get_ssh) cat '\(root.path)/ssh';; get_vnc) cat '\(root.path)/vnc';; esac\n", "usr/local/bin/raspi-config", isProgram: true)
            try write("#!/bin/bash\n" + said + "if [ \"$1\" = --set ]; then printf '%s\\n' \"$3\" > '\(root.path)/name'; else cat '\(root.path)/name'; fi\n", "bin/scutil", isProgram: true)
            // As on a new macOS: it finds every configuration wrong until the computer has keys of its own
            try write("#!/bin/bash\n" + said + "[ -e '\(root.path)/host-keys' ] && [ ! -e '\(root.path)/no-sshd' ]\n", "bin/sshd", isProgram: true)
            try write("#!/bin/bash\n" + said + "[ \"$*\" = -A ] && touch '\(root.path)/host-keys'\n", "bin/ssh-keygen", isProgram: true)
            try write("#!/bin/bash\ncase $2 in -list) printf '_spotlight 89\\nlater 502\\nroot 0\\n_odd 600\\nkim 501\\n';; -read) echo 'NFSHomeDirectory: \(root.path)/home';; esac\n[ \"$2\" != /Users/kim ] || :\n", "bin/dscl", isProgram: true)
            try write("#!/bin/bash\n" + said + "[ \"$1 $2 $3\" = '-H -u kim' ] || exit 9; shift 3; exec \"$@\"\n", "bin/sudo", isProgram: true)
        }

        func run() async throws { try await Command(arguments: ["/bin/bash", root.appending(path: FirstSettings.scriptPlace).path, root.path], folder: root, environment: ["PATH": "/usr/bin:/bin"], log: root.appending(path: "log")).run() }
        func remove() { try? FileManager.default.removeItem(at: root) }
        var asked: [String] { (text("asked") ?? "").split(separator: "\n").map(String.init) }
        var isGone: Bool { ![FirstSettings.listPlace, FirstSettings.scriptPlace, FirstSettings.launchdPlace, "Library/Application Support/pitayaOS"].contains(where: has) }
        var report: String { text("private/var/log/pitayaOS-first-settings.log") ?? "" }
    }

    @Test func everythingIsSetOnceAndNothingStays() async throws {
        let drive = try Drive(FirstSettings(computerName: "Kim’s Kitchen Pi", remoteLogin: .key, publicKey: Self.key + " me@mac", screenSharing: true, timeZone: "Europe/Berlin"))
        defer { drive.remove() }
        try drive.write("ssh-rsa AAAA another", "home/.ssh/authorized_keys")   // without an end of its line
        try await drive.run()
        #expect(drive.text("home/.ssh/authorized_keys") == "ssh-rsa AAAA another\n\(Self.key) me@mac\n", "\(drive.report)")
        #expect(drive.text("name") == "Kim’s Kitchen Pi\n" && drive.asked.contains("raspi-config nonint do_hostname Kims-Kitchen-Pi"))
        #expect(drive.text("etc/ssh/sshd_config.d/010-pitayaOS.conf")?.contains("\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n") == true)
        #expect(drive.asked.contains("raspi-config nonint do_vnc 0") && drive.asked.contains("raspi-config nonint do_change_timezone Europe/Berlin") && drive.isGone && drive.report.contains("done"))
        // The key comes before the door is opened
        let key = try #require(drive.asked.firstIndex { $0.hasPrefix("sudo") }), door = try #require(drive.asked.firstIndex(of: "raspi-config nonint do_ssh 0"))
        #expect(key < door)
    }

    /// An update may bring the list once more. What the person has changed since then stays, and a key doesn't stay on the partition that everybody can read.
    @Test(arguments: [true, false]) func laterPackageChangesNothing(worked: Bool) async throws {
        let settings = FirstSettings(computerName: "Pi", remoteLogin: .password, wifiName: "a", wifiPassword: "password"), drive = try Drive(settings)
        defer { drive.remove() }
        if !worked { try drive.write("", "no-do_ssh") }
        for _ in 0..<(worked ? 1 : 3) { try await drive.run() }
        #expect(drive.isGone, "\(drive.report)")
        for file in ["asked", "joined", "no-do_ssh"] where drive.has(file) { try FileManager.default.removeItem(at: drive.root.appending(path: file)) }
        try drive.write("Changed\n", "name")
        try drive.bring(settings)
        try await drive.run()
        #expect(drive.asked.isEmpty && drive.text("name") == "Changed\n" && !drive.has("joined"), "\(drive.report)")
        #expect(drive.isGone && !drive.has("firmware/pitaya-setup/wifi") && drive.report.contains("nothing is changed"))
    }

    @Test func onlyWhatWasChosen() async throws {
        let drive = try Drive(FirstSettings(remoteLogin: .password))
        defer { drive.remove() }
        try await drive.run()
        #expect(drive.asked == ["raspi-config nonint do_ssh 0", "raspi-config nonint get_ssh"] && drive.isGone)
        #expect(!drive.has("etc/ssh/sshd_config.d/010-pitayaOS.conf") && !drive.has("home/.ssh"))
    }

    /// Whoever wants a key only must not get an open door with passwords.
    @Test(arguments: ["no-sshd", "a file in place of .ssh"]) func withoutTheKeySSHStaysOff(fault: String) async throws {
        let drive = try Drive(FirstSettings(remoteLogin: .key, publicKey: Self.key))
        defer { drive.remove() }
        try drive.write("", fault == "no-sshd" ? fault : "home/.ssh")
        for attempt in 1...3 {
            #expect(!drive.isGone)
            try await drive.run()
            #expect(!drive.asked.contains("raspi-config nonint do_ssh 0") && drive.report.contains("try \(attempt) of 3"))
        }
        #expect(drive.isGone && drive.report.contains("no more tries") && drive.report.contains("SSH takes no passwords"))
    }

    @Test func whatFailsIsTriedAgainAndTheRestIsDone() async throws {
        let drive = try Drive(FirstSettings(computerName: "Pi", screenSharing: true))
        defer { drive.remove() }
        try drive.write("", "no-do_vnc")
        try await drive.run()
        #expect(drive.text("name") == "Pi\n" && !drive.isGone && drive.report.contains("FAILED: Screen Sharing"))
        try FileManager.default.removeItem(at: drive.root.appending(path: "no-do_vnc"))
        try await drive.run()
        #expect(drive.isGone && drive.report.contains("right: Screen Sharing"))
    }

    /// Text from the list never becomes a command.
    @Test func aNameIsOnlyAName() async throws {
        let name = "a $(touch hit) `touch hit` \"; touch hit; '"
        let drive = try Drive(FirstSettings(computerName: name))
        defer { drive.remove() }
        try await drive.run()
        #expect(drive.text("name") == name + "\n" && !drive.has("hit") && !drive.has("home/hit"))
    }

    @Test func itWaitsForTheAccount() async throws {
        let drive = try Drive(FirstSettings(remoteLogin: .password))
        defer { drive.remove() }
        try FileManager.default.removeItem(at: drive.root.appending(path: "private/var/db/.AppleSetupDone"))
        async let run: Void = drive.run()
        try await Task.sleep(for: .seconds(2))
        #expect(drive.asked.isEmpty)
        try drive.write("", "private/var/db/.AppleSetupDone")
        try await run
        #expect(drive.isGone && drive.asked.count == 2)
    }

    @Test func networkIsJoinedAndItsKeyGoesAway() async throws {
        let drive = try Drive(FirstSettings(wifiName: "Café", wifiPassword: "password"))
        defer { drive.remove() }
        try drive.write("the package", "firmware/pitaya-setup/package.tgz")
        try await drive.run()
        #expect(drive.text("joined")?.hasPrefix("Café\n") == true && drive.text("joined")?.count == 5 + 65 && drive.text("rights") == "600\n", "\(drive.report)")
        #expect(!drive.has("firmware/pitaya-setup/wifi") && drive.has("firmware/pitaya-setup/package.tgz") && drive.isGone && drive.report.contains("right: Wi-Fi"))
        #expect(!drive.report.contains("password") && !drive.report.contains(FirstSettings.wifiKey(name: "Café", password: "password")))
    }

    /// The key leaves the partition that everybody can read before Apple's setup is done, and not only when the network is there.
    @Test func keyIsTakenAtOnce() async throws {
        let drive = try Drive(FirstSettings(wifiName: "a", wifiPassword: "password"))
        defer { drive.remove() }
        try FileManager.default.removeItem(at: drive.root.appending(path: "private/var/db/.AppleSetupDone"))
        async let run: Void = drive.run()
        // However busy this Mac is: it has to come while the setup is still open
        for _ in 0..<600 where drive.has("firmware/pitaya-setup/wifi") { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!drive.has("firmware/pitaya-setup/wifi") && drive.has("\(FirstSettings.folder)/wifi") && !drive.has("joined"))
        try drive.write("", "private/var/db/.AppleSetupDone")
        try await run
        #expect(drive.has("joined") && drive.isGone)
    }

    @Test func networkOutOfReach() async throws {
        let drive = try Drive(FirstSettings(wifiName: "a", wifiPassword: "password"))
        defer { drive.remove() }
        try drive.write("3", "join-ends")
        try await drive.run()
        #expect(!drive.isGone && drive.report.contains("macOS keeps the network"))
        // Now macOS knows it, and the script calls it unchanged: it is still the same network
        try drive.write("4", "join-ends")
        try await drive.run()
        #expect(!drive.isGone && !drive.report.contains("unchanged"))
        // macOS has joined it by itself since then
        try drive.write("192.0.2.1", "address")
        try FileManager.default.removeItem(at: drive.root.appending(path: "joined"))
        try await drive.run()
        #expect(drive.isGone && !drive.has("joined") && drive.report.contains("joined already"))
    }

    /// Until macOS has kept it for good, the key is still needed.
    @Test(arguments: [(5, "not kept the network for every account"), (1, "has not kept the network")]) func networkThatIsNotKept(ends: Int, says: String) async throws {
        let drive = try Drive(FirstSettings(wifiName: "a", wifiPassword: "password"))
        defer { drive.remove() }
        try drive.write("\(ends)", "join-ends")
        try await drive.run()
        #expect(!drive.isGone && drive.has("\(FirstSettings.folder)/wifi") && drive.report.contains(says) && drive.report.contains("again at the next start"))
        try drive.write("0", "join-ends")
        try await drive.run()
        #expect(drive.isGone && drive.report.contains("right: Wi-Fi"))
    }

    /// The app brings InfineonCYW43455's own script, and it is one that bash of macOS can read.
    @Test func wifiScriptIsThere() throws {
        let script = try #require(FirstSettings.wifiScript)
        #expect(try String(contentsOf: script, encoding: .utf8).hasPrefix("#!/bin/bash\n") && Tool.run("/bin/bash", ["-n", script.path]) != nil && FirstSettings.offersWiFi)
    }

    /// Nothing of it stays, also if it never works.
    @Test func keyIsGoneAfterThreeTries() async throws {
        let drive = try Drive(FirstSettings(wifiName: "a", wifiPassword: "password"))
        defer { drive.remove() }
        try drive.write("4", "join-ends")
        for _ in 1...3 { try await drive.run() }
        #expect(drive.isGone && !drive.has("firmware/pitaya-setup/wifi") && drive.report.contains("is unchanged") && drive.report.contains("no more tries"))
    }
}

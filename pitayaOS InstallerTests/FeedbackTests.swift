import Foundation
import Testing
@testable import pitayaOS_Installer

/// What the app fills into a page that everybody can read.
@MainActor struct FeedbackTests {
    private let cleaner = Cleaner(names: ["Holiday Photos", "Kitchen Pi", "Kitchen-Pi", "HomeNet 5G"])

    @Test func nothingSaysWhoItIs() {
        let user = NSUserName(), full = NSFullUserName()
        for (text, secrets) in [
            ("“/Users/\(user)/Secret Project/xnu” isn’t a git repository.", [user, "Secret"]), ("open /Users/somebody else/a b/c.txt: no such file", ["somebody", "a b"]), ("~/Library/Mobile Documents/x failed", ["Mobile"]),
            ("“Holiday Photos” is in use, and holiday photos too", ["Holiday", "holiday"]), ("/Volumes/Holiday Photos/Install.app is gone", ["Holiday"]), ("joined HomeNet 5G as Kitchen-Pi", ["HomeNet", "Kitchen"]),
            ("by \(full) on \(ProcessInfo.processInfo.hostName)", [full, ProcessInfo.processInfo.hostName]), ("mail me@example.com, me+x@mail.example.org", ["example"]), ("en0 00:00:5e:00:53:78 192.0.2.23 fe80::1c2d:3e4f:5a6b:7c8d", ["00:00:5e", "192.0.2", "fe80", "7c8d"]),
            ("serial C02XK1ABCDEF, drive S6Z2NJ0W123456, board 10000000abcd1234, ECID 0x000A1B2C3D4E5F60", ["C02XK", "S6Z2", "abcd1234", "1B2C3D"]), ("disk 1F2E3D4C-0000-4000-8000-ABCDEF012345 gone", ["1F2E3D4C", "ABCDEF012345"]), ("/private/var/folders/zz/abc123/T/x", ["abc123"]),
        ] {
            let clean = cleaner.clean(text)
            for secret in secrets where secret.count > 2 { #expect(!clean.contains(secret), "\(secret) is in “\(clean)”") }
        }
    }

    /// What helps to find a fault stays.
    @Test func theRestStays() {
        let commit = "dfa28c445e9c4173a1d774bf776d58725d752fe1"
        for text in ["xnu: “tools/bcm2712/build.sh” failed.", "commit \(commit)", "macOS 26.7.5 (25G450), Mac16,1", "BroadcomBCM2712Display and BCM2712D0", "KDK_26.7.5_25G450.kdk", "error 0x1234 at line 12:34:56", "The Kernel Debug Kit is for build 25G450."] { #expect(cleaner.clean(text) == text) }
        let log = cleaner.clean("/Users/\(NSUserName())/Library/Caches/io.xcr.pitayaOS-Installer/Sources/xnu/osfmk/a.c:12: error: x")
        #expect(log == "<work folder>/Sources/xnu/osfmk/a.c:12: error: x")
    }

    @Test func addressIsWholeAndSafe() throws {
        var feedback = Feedback(app: "pitayaOS Installer 0.1", lists: "a & b", mac: "Mac16,1", board: "Raspberry Pi 500+", step: "Build: Building xnu", error: String(repeating: "é", count: 5000) + "end")
        for kind in Feedback.Kind.allCases {
            let address = feedback.address(kind), parts = try #require(URLComponents(url: address, resolvingAgainstBaseURL: false)), items = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            #expect(address.absoluteString.hasPrefix("https://github.com/\(Feedback.repository)/issues/new?template=\(kind.rawValue).yml") && items["lists"] == "a & b" && !address.absoluteString.contains("+"))
            #expect((items["error"]?.hasSuffix("end") == true) == (kind != .idea) && (items["mac"] == nil) == (kind == .idea))
        }
        feedback.error = ""
        #expect(!feedback.address(.failed).absoluteString.contains("error="))
        #expect(Feedback.thisMac.contains("macOS ") && !Feedback.thisMac.contains(ProcessInfo.processInfo.hostName))
    }

    /// The form's fields have the names that the app fills in. Another name would be passed over without a word.
    @Test func formsHaveTheFields() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: ".github/ISSUE_TEMPLATE")
        for kind in Feedback.Kind.allCases {
            let form = try String(contentsOf: folder.appending(path: "\(kind.rawValue).yml"), encoding: .utf8)
            for field in ["what", "app", "lists"] + (kind == .idea ? [] : ["mac", "board", "step", "error"]) { #expect(form.contains("    id: \(field)\n"), "\(kind): \(field)") }
        }
    }

    /// A failed build with secrets in its error, its log and its drive.
    @Test func failedBuildGivesNothingAway() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), log = folder.appending(path: "xnu.log"); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a\n/Users/\(NSUserName())/Private/x.c:1: error\nserial C02XK1ABCDEF\n".utf8).write(to: log)
        let copy = try cleaner.copy(of: log, into: folder.appending(path: "Feedback")), text = try String(contentsOf: copy, encoding: .utf8)
        #expect(!text.contains(NSUserName()) && !text.contains("Private") && !text.contains("C02XK") && text.hasPrefix("a\n") && text.contains("error"))
        // Only the end of a long one, from the start of a line
        try Data((String(repeating: "Holiday Photos line\n", count: 200_000) + "last\n").utf8).write(to: log)
        let long = try String(contentsOf: cleaner.copy(of: log, into: folder.appending(path: "Feedback")), encoding: .utf8)
        #expect(long.hasSuffix("last\n") && !long.contains("Holiday") && !long.contains("Photos") && long.utf8.count < 3 << 20)

        let model = InstallerModel(engine: SimulatedBuildEngine(), lists: OldLists.folder)
        model.firstSettings.computerName = "Grandma’s Pi"; model.boardID = "pi5"
        #expect(model.feedback.board.hasPrefix("Raspberry Pi 5 (") && model.feedback.rows.allSatisfy { !$0.1.contains("Grandma") && !$0.1.contains("/Users/") })
    }

    @Test func noticeComesOnceForEachVersion() throws {
        let name = "test-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name)); defer { defaults.removePersistentDomain(forName: name) }
        let model = InstallerModel(engine: SimulatedBuildEngine(), defaults: defaults)
        #expect(model.needsNotice)
        model.noticeWasRead()
        #expect(!model.needsNotice && !InstallerModel(engine: SimulatedBuildEngine(), defaults: defaults).needsNotice)
        defaults.set("pitayaOS Installer 0.0.1", forKey: "NoticeRead")
        #expect(InstallerModel(engine: SimulatedBuildEngine(), defaults: defaults).needsNotice)
    }
}

import Darwin
import Foundation
import Testing
@testable import pitayaOS_Installer

/// The small volume with the graphics files for FileVault's password page.
struct PasswordPageTests {
    private func folder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// macOS itself says what is in it, and whose it is.
    @Test func volumeIsAsTheKernelWantsIt() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appending(path: "Graphics.bundle"), program = bundle.appending(path: "Contents/MacOS/Graphics")
        for path in ["Contents/MacOS", "Contents/Resources/deep/er"] { try FileManager.default.createDirectory(at: bundle.appending(path: path), withIntermediateDirectories: true) }
        try Data(repeating: 7, count: 3_000_001).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        for index in 0..<150 { try Data("\(index)".utf8).write(to: bundle.appending(path: "Contents/Resources/deep/er/\(index)")) }
        let tools = DiskTools(log: folder.appending(path: "log")), file = try await PasswordPage(bundle: bundle, work: folder, tools: tools).make()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Graphics.bundle", "log"])

        // Head and checksums are those of Recovery's partition
        let whole = folder.appending(path: "password.img"), raw = folder.appending(path: "raw.dmg")
        try file.write(to: whole)
        let bytes = try await RecoveryPartition.check(FileHandle(forReadingFrom: whole), at: 0, size: Int64(file.count))
        #expect(bytes % (1 << 20) == 0 && file.count == Int(bytes) + 1 << 20 && file.count <= PasswordPage.mostBytes)
        try file.dropFirst(1 << 20).write(to: raw)

        let mount = folder.appending(path: "mount"), attached = try await AttachedImage.attach(raw, readOnly: true, owners: true, tools: tools)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        var seen = 0
        do {
            try await tools.run(["/usr/sbin/diskutil", "mount", "readOnly", "nobrowse", "-mountOptions", "owners", "-mountPoint", mount.path, attached.disk], tries: 3, or: "not mounted")
            for path in try FileManager.default.subpathsOfDirectory(atPath: mount.path) where path.hasPrefix("Graphics.bundle") {
                var about = stat()
                try #require(lstat(mount.appending(path: path).path, &about) == 0)
                #expect(about.st_uid == 0 && about.st_gid == 0 && about.st_flags == UInt32(SF_RESTRICTED) && about.st_mode & 0o022 == 0, "\(path)")
                if path.hasSuffix("/Graphics") { #expect(about.st_mode & 0o777 == 0o755 && about.st_size == 3_000_001) }
                seen += 1
            }
        } catch {
            try? await attached.detach()
            throw error
        }
        try await attached.detach()
        #expect(seen == 150 + 7)
    }

    @Test func volumeThatNobodyCouldMend() {
        var good = Data(count: 2 << 20)
        for at in [1024, good.count - 1024] { good.replaceSubrange(at..<at + 2, with: Data("H+".utf8)); good.write(UInt32(1 << 8).bigEndian, at: at + 4); good.write(UInt32(4096).bigEndian, at: at + 40) }
        #expect(throws: Never.self) { try PasswordPage.check(good) }
        // Not closed, with a journal, other blocks, no copy of the header, a wrong size
        for (at, value) in [(1028, 0), (1028, 1 << 8 | 1 << 13), (1028, 1 << 8 | 1 << 11), (1064, 512), (good.count - 1024, 0)] as [(Int, UInt32)] {
            var bad = good; bad.write(value.bigEndian, at: at)
            #expect(throws: PasswordPage.Failure.self, "\(at) \(value)") { try PasswordPage.check(bad) }
        }
        #expect(throws: PasswordPage.Failure.self) { try PasswordPage.check(good + Data(count: 512)) }
    }

    /// One without the other does nothing, and today's parts have neither.
    @Test func bothSidesHaveToKnowIt() {
        #expect(PasswordPage.isKnown(to: Data("a\0PitayaPage\0b".utf8)) && !PasswordPage.isKnown(to: Data("PitayaPages\0PitayaPage".utf8)))
        #expect(PasswordPage.isRead(by: Data("xPASSWORDIMGx".utf8)) && !PasswordPage.isRead(by: Data("password.img".utf8)))
    }
}

import CryptoKit
import Foundation
import Testing
@testable import pitayaOS_Installer

/// The radio chip's files, from made-up packages. Nothing is downloaded.
struct RadioFirmwareTests {
    private func folder() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "radio tests \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func sum(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    /// A .deb with these files, made with macOS's own tar.
    private func package(_ files: [String: String], links: [String: String] = [:], in folder: URL, archive: String = "data.tar.gz") throws -> Data {
        let root = folder.appending(path: UUID().uuidString), manager = FileManager.default
        for (path, text) in files {
            try manager.createDirectory(at: root.appending(path: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: root.appending(path: path))
        }
        for (path, target) in links { try manager.createSymbolicLink(atPath: root.appending(path: path).path, withDestinationPath: target) }
        let tar = folder.appending(path: UUID().uuidString)
        try #require(Tool.run("/usr/bin/tar", ["-c", archive.hasSuffix("xz") ? "-J" : "-z", "-f", tar.path, "-C", root.path, "."]) != nil)
        func entry(_ name: String, _ data: Data) -> Data {
            func field(_ text: String, _ size: Int) -> Data { Data(text.padding(toLength: size, withPad: " ", startingAt: 0).utf8) }
            return field(name, 16) + field("0", 12) + field("0", 6) + field("0", 6) + field("100644", 8) + field(String(data.count), 10) + Data([0x60, 0x0A]) + data + Data(count: data.count % 2)
        }
        return Data("!<arch>\n".utf8) + entry("debian-binary", Data("2.0\n".utf8)) + entry("control.tar.gz", Data("odd".utf8)) + entry(archive, try Data(contentsOf: tar))
    }

    private func firmware(_ files: [String: (path: String, text: String)], in folder: URL) -> RadioFirmware {
        var needs = BuildNeeds()
        needs.firmwareFiles = files.keys.sorted()
        needs.firmwarePackages = [.init(url: "https://example.com/a.deb", bytes: 1, sha256: "", files: files.mapValues { .init(path: $0.path, sha256: sum($0.text)) })]
        return RadioFirmware(needs: needs, folder: folder.appending(path: "kept"))
    }

    @Test(arguments: ["data.tar.gz", "data.tar.xz"]) func packagesAreRead(archive: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let radio = firmware(["a.bin": ("usr/lib/x/other-name.bin", "one"), "b.txt": ("usr/lib/y/b.txt", "two")], in: folder), file = folder.appending(path: "any.deb")
        #expect(radio.canDownload && radio.missing == ["a.bin", "b.txt"])
        try package(["usr/lib/x/other-name.bin": "one", "usr/lib/y/b.txt": "two", "usr/lib/y/c.txt": "three"], in: folder, archive: archive).write(to: file)
        try await radio.add([file])
        #expect(radio.missing.isEmpty)
        #expect(try String(contentsOf: radio.folder.appending(path: "a.bin"), encoding: .utf8) == "one")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: radio.folder.path)) == ["a.bin", "b.txt"])
    }

    /// Another version, a link in place of the file, or something else altogether.
    @Test func wrongPackagesAreRefused() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let radio = firmware(["a.bin": ("usr/lib/a.bin", "one")], in: folder), file = folder.appending(path: "any.deb")
        func problem(_ data: Data) async throws -> String {
            try data.write(to: file)
            do { try await radio.add([file]) } catch { return error.localizedDescription }
            return ""
        }
        #expect(try await problem(package(["usr/lib/a.bin": "other"], in: folder)).contains("another version of a.bin"))
        #expect(try await problem(package(["usr/lib/b.bin": "one"], in: folder)).contains("none of the files"))
        // The link leads to a file on this Mac
        try Data("one".utf8).write(to: folder.appending(path: "secret"))
        #expect(try await problem(package(["usr/lib/b.bin": "one"], links: ["usr/lib/a.bin": folder.appending(path: "secret").path], in: folder)) != "")
        #expect(try await problem(Data("no package".utf8)).contains("isn’t a Debian package"))
        #expect(radio.missing == ["a.bin"])
        let good = try package(["usr/lib/a.bin": "one"], in: folder)
        for count in [0, 8, 40, 68, 100, 200] { #expect(throws: RadioFirmware.Failure.self) { try RadioFirmware.contentsArchive(of: good.prefix(count)) } }
        for at in stride(from: 0, to: good.count, by: 3) { var bad = good; bad[at] ^= 0x55; _ = try? RadioFirmware.contentsArchive(of: bad) }   // must not crash
    }

    @Test func filesAndFoldersAreTaken() async throws {
        let folder = try folder(), manager = FileManager.default; defer { try? manager.removeItem(at: folder) }
        let radio = firmware(["a.bin": ("a", "one"), "b.txt": ("b", "two")], in: folder), system = folder.appending(path: "system/lib/firmware/brcm")
        try manager.createDirectory(at: system, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: system.appending(path: "real.bin"))
        try manager.createSymbolicLink(atPath: system.appending(path: "a.bin").path, withDestinationPath: "real.bin")
        try await radio.add([folder.appending(path: "system")])
        #expect(radio.missing == ["b.txt"])
        #expect(try String(contentsOf: radio.folder.appending(path: "a.bin"), encoding: .utf8) == "theirs")
        // The rest a moment later
        try Data("two".utf8).write(to: folder.appending(path: "b.txt"))
        try await radio.add([folder.appending(path: "b.txt")])
        #expect(radio.missing.isEmpty)
        await #expect(throws: RadioFirmware.Failure.self) { try await radio.add([folder.appending(path: "nothing")]) }
        try Data().write(to: folder.appending(path: "b.txt"))
        await #expect(throws: RadioFirmware.Failure.self) { try await radio.add([folder.appending(path: "b.txt")]) }
        #expect(try String(contentsOf: radio.folder.appending(path: "b.txt"), encoding: .utf8) == "two")
    }

    /// The list for the installer says where all four files come from.
    @Test func listIsComplete() throws {
        let distribution = try Distribution.load(from: Distribution.bundled), list = try #require(distribution.macOS.first { $0.build == "25G450" }), board = try #require(distribution.boards.first { $0.id == "pi5" })
        let needs = BuildNeeds(list: list, board: board, values: ["wireless": .toggle(true)]), radio = RadioFirmware(needs: needs)
        #expect(radio.canDownload && radio.names.count == 4 && radio.bytes < 10_000_000 && needs.firmwareLicense?.hasPrefix("https://") == true)
        for package in radio.packages {
            #expect(package.url.hasPrefix("https://archive.raspberrypi.com/") && package.sha256.count == 64)
            for file in package.files.values { #expect(Distribution.isInside(file.path) && file.sha256.count == 64) }
        }
    }
}

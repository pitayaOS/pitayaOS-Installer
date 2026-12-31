import Foundation

/// The graphics files once more, for FileVault's password page. While a drive is locked, macOS runs from a small system of Apple's, and what we have installed lies on the locked volume.
/// The loader puts this small volume into memory, only if the drive is locked, and the kernel mounts it where macOS looks for graphics files. Without it the page comes as before, drawn by the processor.
nonisolated struct PasswordPage: Sendable {
    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The graphics files for FileVault’s password page couldn’t be made: \(what)" }
    }

    /// On FIRMWARE. The name is fixed in planckBoot.
    static let fileName = "password.img"
    /// In the device tree of macOS, between the loader and the kernel. Nobody sees the volume's name.
    static let name = "PitayaPage"
    /// The loader takes no more, with the head.
    static let mostBytes = 128 << 20

    /// The same that goes into the package, so that the two are of one build.
    let bundle: URL
    let work: URL
    let tools: DiskTools

    /// Whether something in macOS's kernel collection knows the volume.
    static func isKnown(to collection: Data) -> Bool { collection.range(of: Data("\(name)\0".utf8)) != nil }
    static func isRead(by loader: Data) -> Bool { loader.range(of: Data(LoaderBuilder.shortName(fileName).utf8)) != nil }

    func make() async throws -> Data {
        let manager = FileManager.default, folder = work.appending(path: ".page-\(UUID().uuidString)"), root = folder.appending(path: "files")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let copy = root.appending(path: bundle.lastPathComponent), image = folder.appending(path: "page.dmg")
        try manager.copyItem(at: bundle, to: copy)
        let used = try KernelCollection.letEverybodyRead(root)
        // Room for the volume's own lists and for the rest of each block. In whole MB: the loader rounds up, and HFS+ has a copy of its header at the very end
        let size = used / (1 << 20) * 6 / 5 + 8, tools = tools
        guard (size + 1) << 20 <= Self.mostBytes else { throw Failure(what: "they are too large.") }
        // It goes on to its end also if the build is cancelled, as with the image of the kexts
        try await Task.detached { try await tools.run(["/usr/bin/hdiutil", "create", "-quiet", "-size", "\(size)m", "-fs", "HFS+", "-layout", "NONE", "-volname", Self.name, "-srcfolder", root.path, "-format", "UDRW", image.path], or: "The volume wasn’t made.") }.value
        try Task.checkCancellation()
        var volume = try Data(contentsOf: image)
        try HFSVolume.giveToRoot(&volume, restricted: true)
        try Self.check(volume)
        try volume.write(to: image)
        let attached = try await Task.detached { try await AttachedImage.attach(image, readOnly: true, tools: tools) }.value
        do {
            try await attached.mounted(attached.disk, readOnly: true) { mounted in
                try await tools.run(["/usr/bin/diff", "-r", copy.path, mounted.appending(path: copy.lastPathComponent).path], or: "The files in the volume aren’t those that were built.")
            }
        } catch {
            try? await attached.detach()
            throw error
        }
        try await attached.detach()
        return RecoveryPartition.file(of: volume)
    }

    /// Nobody can mend the volume where it is used, and the kernel mounts it only if all is in order.
    static func check(_ volume: Data) throws {
        guard volume.count > 1 << 20, volume.count % (1 << 20) == 0 else { throw Failure(what: "the volume has a wrong size.") }
        func attributes(_ at: Int) -> UInt32 { UInt32(bigEndian: volume.read(UInt32.self, at: at + 4)) }
        let header = 1024, copy = volume.count - 1024
        guard volume[header..<header + 2] == Data("H+".utf8), volume[copy..<copy + 2] == Data("H+".utf8), UInt32(bigEndian: volume.read(UInt32.self, at: header + 40)) == 4096 else { throw Failure(what: "it isn’t a volume as the kernel wants it.") }
        // Bit 8: it was closed properly. Bit 11: it wasn't. Bit 13: it has a journal. Apple's programs don't say the first one in the copy
        guard attributes(header) & (1 << 8 | 1 << 11 | 1 << 13) == 1 << 8, attributes(copy) & (1 << 11 | 1 << 13) == 0 else { throw Failure(what: "its volume wasn’t closed properly, or it has a journal.") }
    }
}

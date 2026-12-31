import CryptoKit
import Foundation

/// The files that a board's radio chip needs at every start. They aren't ours, and the app doesn't bring them along: the user has them already, or lets the app download them from their maker's own server.
/// They end up in one folder of the app, under the names that the loader looks for.
nonisolated struct RadioFirmware: Sendable {
    /// One of the maker's packages, for Debian (.deb), and what of it is needed.
    struct Package: Decodable, Hashable, Sendable {
        struct File: Decodable, Hashable, Sendable {
            /// Below the package's root. Never the name of a link: the usual names are partly links that only the installation makes.
            let path: String
            let sha256: String
        }

        let url: String
        let bytes: Int
        let sha256: String
        /// By the name that the loader looks for.
        let files: [String: File]
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    let names: [String]
    let packages: [Package]
    let folder: URL

    init(needs: BuildNeeds, folder: URL = WorkFolder.standard.root.appending(path: "Radio Firmware")) {
        (names, packages, self.folder) = (needs.firmwareFiles, needs.firmwarePackages, folder)
    }

    var bytes: Int { packages.map(\.bytes).reduce(0, +) }
    /// Whether the packages have everything that is needed.
    var canDownload: Bool { !packages.isEmpty && Set(names).isSubset(of: packages.flatMap(\.files.keys)) }
    var missing: [String] { names.filter { !FileManager.default.isReadableFile(atPath: folder.appending(path: $0).path) } }

    /// The largest of the files has 0.6 MB, and the largest package 6. Whatever is far beyond that is something else.
    private static let mostInFile = 4 << 20, mostInPackage = 64 << 20

    // MARK: From the maker's server

    @concurrent func download() async throws {
        for package in packages {
            guard let address = URL(string: package.url), address.scheme == "https" else { throw Failure(errorDescription: "The lists have no proper address for the radio firmware.") }
            let data: Data
            do {
                let (body, answer) = try await URLSession.shared.data(from: address)
                guard (answer as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: "\(address.host() ?? "The server") doesn’t have “\(address.lastPathComponent)” any more. Choose the files yourself, or continue without.") }
                data = body
            } catch let error as URLError where error.code != .cancelled {
                throw Failure(errorDescription: "The radio firmware couldn’t be downloaded: \(error.localizedDescription)")
            }
            guard data.count == package.bytes, Self.sum(data) == package.sha256 else { throw Failure(errorDescription: "“\(address.lastPathComponent)” isn’t the file that this version was made for. Nothing of it was used.") }
            try await take(package: data)
        }
        guard missing.isEmpty else { throw Failure(errorDescription: "The downloaded packages don’t have \(missing.formatted()).") }
    }

    // MARK: From the user

    /// Folders, the maker's packages, or the files themselves, in any number and one after the other. What is still missing afterwards, `missing` says.
    @concurrent func add(_ items: [URL]) async throws {
        var found = false
        for item in items {
            try Task.checkCancellation()
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                // In the folder itself, or where a copy of Raspberry Pi OS has them
                for name in names { if let file = ["", "brcm", "lib/firmware/brcm", "usr/lib/firmware/brcm"].map({ item.appending(path: $0).appending(path: name) }).first(where: { FileManager.default.isReadableFile(atPath: $0.path) }) {
                    try keep(Self.contents(of: file, most: Self.mostInFile), as: name)
                    found = true
                } }
            } else if names.contains(item.lastPathComponent) {
                try keep(Self.contents(of: item, most: Self.mostInFile), as: item.lastPathComponent)
                found = true
            } else if item.pathExtension.lowercased() == "deb" {
                try await take(package: Self.contents(of: item, most: Self.mostInPackage))
                found = true
            }
        }
        if !found { throw Failure(errorDescription: "None of the files is in there: \(names.formatted()).") }
    }

    // MARK: Packages

    /// Takes the known files out of a package, whichever of the packages it is. Their checksums have to be right, so another version of the package does only if these files are the same in it.
    private func take(package data: Data) async throws {
        let (name, archive) = try Self.contentsArchive(of: data), manager = FileManager.default
        let work = URL.temporaryDirectory.appending(path: "radio-\(UUID().uuidString)"), file = work.appending(path: name), output = work.appending(path: "output"), log = work.appending(path: "log")
        try manager.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); defer { try? manager.removeItem(at: work) }
        try archive.write(to: file)
        var count = 0, others: [String] = []
        for (target, wanted) in packages.flatMap(\.files).sorted(by: { $0.key < $1.key }) where names.contains(target) && Distribution.isInside(wanted.path) {
            // Nothing is unpacked to a place of the package's choosing, and no link is followed: tar prints this one file, and we give it its name
            let command = Command(arguments: ["/usr/bin/tar", "-xOf", file.path, "./" + wanted.path], folder: work, environment: ["PATH": "/usr/bin:/bin"], log: log, output: output)
            do { try await command.run() } catch is Command.Failure { continue }
            let contents = try Self.contents(of: output, most: Self.mostInFile)
            guard Self.sum(contents) == wanted.sha256 else { others.append(target); continue }
            try keep(contents, as: target)
            count += 1
        }
        if count == 0 { throw Failure(errorDescription: others.isEmpty ? "This package has none of the files that are needed." : "This package has another version of \(others.formatted()) than this app was made for.") }
    }

    /// A .deb is an archive of "ar": a line of eight letters, then each file behind a header of 60 bytes. The one with the contents is called data.tar, compressed in one of several ways.
    static func contentsArchive(of package: Data) throws -> (name: String, data: Data) {
        let package = Data(package), damaged = Failure(errorDescription: "This isn’t a Debian package, or it is damaged.")
        guard package.starts(with: Data("!<arch>\n".utf8)) else { throw damaged }
        var at = 8
        while at + 60 <= package.count {
            let header = package[at..<at + 60], name = String(decoding: header.prefix(16), as: UTF8.self).trimmingCharacters(in: [" ", "/"])
            guard header.suffix(2) == Data([0x60, 0x0A]), let size = Int(String(decoding: header.dropFirst(48).prefix(10), as: UTF8.self).trimmingCharacters(in: .whitespaces)), size >= 0, size <= package.count - at - 60 else { throw damaged }
            if ["data.tar.xz", "data.tar.gz", "data.tar.zst", "data.tar"].contains(name) { return (name, package.subdata(in: at + 60..<at + 60 + size)) }
            at += 60 + size + size % 2
        }
        throw damaged
    }

    private func keep(_ data: Data, as name: String) throws {
        guard Distribution.isInside(name), !name.contains("/") else { throw Failure(errorDescription: "The lists have no proper name for a file of the radio firmware.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: folder.appending(path: name), options: .atomic)
    }

    private static func contents(of file: URL, most: Int) throws -> Data {
        // Links are fine here: in Raspberry Pi OS some of these names are links
        let file = file.resolvingSymlinksInPath(), size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0, size <= most else { throw Failure(errorDescription: "“\(file.lastPathComponent)” isn’t one of the files: its size can’t be right.") }
        return try Data(contentsOf: file)
    }

    private static func sum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

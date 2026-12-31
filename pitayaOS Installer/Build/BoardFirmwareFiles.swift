import CryptoKit
import Foundation

/// The files that the board's own firmware wants beside our start image. They come from Raspberry Pi, are the same for everybody, and are kept once they are here.
nonisolated struct BoardFirmwareFiles: Sendable {
    let firmware: MacOSFile.BoardFirmware
    let folder: URL

    struct Failure: LocalizedError { let errorDescription: String? }

    /// Paths on the partition FIRMWARE, and the contents.
    func get() async throws -> [String: Data] {
        var files: [String: Data] = [:]
        for file in firmware.files {
            try Task.checkCancellation()
            files[file.path] = try await get(file)
        }
        return files
    }

    private func get(_ file: MacOSFile.BoardFirmware.File) async throws -> Data {
        guard Distribution.isInside(file.path), let address = URL(string: firmware.from + file.path), address.scheme == "https" else { throw Failure(errorDescription: "The lists have no proper address for “\(file.path)”.") }
        // Under its checksum: another version is another file
        let kept = folder.appending(path: file.sha256)
        if let data = try? Data(contentsOf: kept), Self.sum(data) == file.sha256 { return data }
        let name = (file.path as NSString).lastPathComponent, data: Data
        do {
            let (body, answer) = try await URLSession.shared.data(from: address)
            guard (answer as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(errorDescription: "Raspberry Pi’s server doesn’t have “\(name)” any more.") }
            data = body
        } catch let error as URLError where error.code != .cancelled {
            throw Failure(errorDescription: "“\(name)” couldn’t be downloaded: \(error.localizedDescription)")
        }
        guard Self.sum(data) == file.sha256 else { throw Failure(errorDescription: "“\(name)” isn’t the file that this version was made for. Nothing was written.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: kept, options: .atomic)
        return data
    }

    private static func sum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

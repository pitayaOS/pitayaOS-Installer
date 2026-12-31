import Foundation

/// What a Raspberry Pi hears that waits on a USB cable. It is held in three calls, so that tests can play the board.
nonisolated protocol PiLink: Sendable {
    /// Says how many bytes come next. 0: there are none.
    func announce(_ bytes: Int) throws(PiLinkProblem)
    func send(_ data: Data) throws(PiLinkProblem)
    func ask(_ bytes: Int) throws(PiLinkProblem) -> Data
}

nonisolated enum PiLinkProblem: Error, Equatable {
    /// It isn't there any more: the cable, or it has gone on by itself, which is what it should do.
    case gone
    /// Not now. The same question again may be answered.
    case silent
    /// macOS doesn't let this app speak to it.
    case refused(String)
}

/// Starts a waiting Raspberry Pi 5 with Raspberry Pi's own small Linux, which offers its drives over the same cable. Nothing of it stays on the board.
/// It follows rpiboot (github.com/raspberrypi/usbboot, Apache-2.0, main.c at the commit below): first a program that sets up the memory, then the board comes back and asks for files by their names.
nonisolated struct PiStarter: Sendable {
    /// By the names that the board asks for.
    let files: [String: Data]

    struct Failure: LocalizedError, Equatable { let errorDescription: String? }

    // MARK: The files

    static let commit = "7def881b7caade5044528a886d5d7c84b64d9ec3"
    /// Raspberry Pi's own. They aren't in this app: whoever wants them gets them from there, as with rpiboot.
    static let source = MacOSFile.BoardFirmware(from: "https://raw.githubusercontent.com/raspberrypi/usbboot/\(commit)/", files: [
        .init(path: "firmware/bootfiles.bin", sha256: "77bb80cbd6b11909c32cf8ca7d890a02052c6681e01e3380dbc48997429c3b06"),
        .init(path: "mass-storage-gadget64/config.txt", sha256: "f74a9db07cd32f418e25754134840b138486e39cda2a4e536042b86c5c67b687"),
        .init(path: "mass-storage-gadget64/boot.img", sha256: "e68d4614a0cbdb8404670e350b2ab261f4233dfba5e05e6d7dd691fd33bf254f"),
    ])
    static let secondStage = "bootcode5.bin", system = "boot.img"

    @concurrent static func downloaded(into folder: URL = WorkFolder.standard.root.appending(path: "Raspberry Pi Starter")) async throws -> PiStarter {
        try PiStarter(downloads: try await BoardFirmwareFiles(firmware: source, folder: folder).get())
    }

    init(downloads: [String: Data]) throws {
        var files = try Self.archive(downloads["firmware/bootfiles.bin"] ?? Data(), below: "2712/")
        // The archive goes first, as in rpiboot
        for name in ["config.txt", Self.system] { files[name] = files[name] ?? downloads["mass-storage-gadget64/\(name)"] }
        guard files[Self.secondStage]?.isEmpty == false, files[Self.system]?.isEmpty == false else { throw Failure(errorDescription: "Raspberry Pi’s starter isn’t whole.") }
        self.files = files
    }

    /// A plain tar: for each file a header of 512 bytes, and its contents filled up to the next 512.
    static func archive(_ data: Data, below folder: String) throws -> [String: Data] {
        let data = Data(data), damaged = Failure(errorDescription: "Raspberry Pi’s starter is damaged.")
        func text(_ at: Int, _ count: Int) -> String { String(decoding: data[at..<at + count].prefix { $0 != 0 }, as: UTF8.self) }
        var files: [String: Data] = [:], at = 0
        while at + 512 <= data.count, data[at] != 0 {
            let name = text(at, 100)
            guard let size = Int(text(at + 124, 12).trimmingCharacters(in: .whitespaces), radix: 8), size >= 0, size <= data.count - at - 512 else { throw damaged }
            if name.hasPrefix(folder), !name.hasSuffix("/") { files[String(name.dropFirst(folder.count))] = data.subdata(in: at + 512..<at + 512 + size) }
            at += 512 + (size + 511) / 512 * 512
        }
        return files
    }

    // MARK: The two talks

    /// To the board's own ROM, right after the button.
    func sendSecondStage(over link: some PiLink, pause: Duration = .seconds(1)) async throws {
        guard let program = files[Self.secondStage] else { return }
        // Its length and room for a signature, which only older boards read
        let message = withUnsafeBytes(of: UInt32(program.count).littleEndian) { Data($0) } + Data(count: 20)
        try link.announce(message.count)
        try link.send(message)
        try link.announce(program.count)
        try link.send(program)
        try await Task.sleep(for: pause)
        do {
            let answer = try link.ask(4)
            if answer.contains(where: { $0 != 0 }) { throw Failure(errorDescription: "The Raspberry Pi didn’t take the program that starts it.") }
        } catch let problem as PiLinkProblem where problem == .gone {
            // It is on its way already
        }
    }

    /// The board asks for files until it has all. True once it has read the whole system, and only then something will come of it.
    func serve(over link: some PiLink, patience: Duration = .seconds(30), pause: Duration = .seconds(1), progress: @Sendable (Double) -> Void = { _ in }) async throws -> Bool {
        var current: Data?, currentName = "", hasSystem = false, heard = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let message: Data
            do { message = try link.ask(Self.question) } catch PiLinkProblem.gone { return hasSystem } catch PiLinkProblem.silent {
                guard ContinuousClock.now - heard < patience else { return hasSystem }
                try await Task.sleep(for: pause)
                continue
            }
            heard = ContinuousClock.now
            guard message.count == Self.question else { throw Failure(errorDescription: "The Raspberry Pi asks for something that this app doesn’t know.") }
            let command = message.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }, name = String(decoding: message.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self)
            do {
                switch command {
                case 0...2 where name.isEmpty: try link.announce(0); return hasSystem
                // It tells of itself, with its numbers. That is nobody's business
                case 0...1 where name.hasPrefix("*"): try link.announce(0)
                case 0:
                    (current, currentName) = (files[name], name)
                    try link.announce(current?.count ?? 0)
                case 1:
                    guard let data = current else { try link.announce(0); continue }
                    try link.announce(data.count)
                    for start in stride(from: 0, to: data.count, by: Self.piece) {
                        try Task.checkCancellation()
                        try link.send(data.subdata(in: start..<min(start + Self.piece, data.count)))
                        if currentName == Self.system { progress(Double(min(start + Self.piece, data.count)) / Double(data.count)) }
                    }
                    hasSystem = hasSystem || currentName == Self.system
                    current = nil
                case 2: return hasSystem
                default: throw Failure(errorDescription: "The Raspberry Pi asks for something that this app doesn’t know.")
                }
            } catch PiLinkProblem.gone { return hasSystem }
        }
    }

    /// A number and a name.
    static let question = 4 + 256
    /// How much goes over the cable at once.
    static let piece = 16 << 10
}

import Foundation

/// Builds planckBoot, and the head in front of it, from the source folder. Works on a copy: others may be working in the folder.
nonisolated struct LoaderBuilder: Sendable {
    /// The project as it is published: github.com/pitayaOS/planckBoot.
    let source: URL
    let compiler: Compiler
    let work: URL
    let environment: [String: String]
    let log: URL

    enum Compiler: Hashable, Sendable {
        /// clang and ld of Xcode. With them the app makes the loader.
        case apple
        /// The folder with aarch64-none-elf-gcc, which planckBoot's own build.sh uses: to compare the two byte for byte.
        case gnu(URL)
    }

    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The loader planckBoot couldn’t be built: \(what)" }
    }

    /// Where the loader lies in memory. The head, the kernel's other cores and the device trees count on it.
    static let base = 0x4100_0000
    /// Its stack ends here and grows down. Between it and the loader has to be some room, so the loader may not fill all of it.
    static let stackEnd = 0x4108_0000
    static let mostBytes = 0x7_0000

    private static let gnuName = "aarch64-none-elf-gcc"
    /// The files of one version of planckBoot, as its own build.sh names them.
    struct Layout: Hashable, Sendable {
        /// What it compiles and joins in one call, in its order: that decides where everything lies in the result.
        var compiled: [String] = []
        /// In C++. It compiles these before that, and joins them behind the others.
        var separate: [String] = []
    }

    /// For the files in C++.
    private static let separateFlags = ["-std=gnu++20", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics"]
    private static let head = "head.S"
    /// The loader runs without address translation. There an access that isn't aligned stops it, and nobody has switched on the registers for fractions.
    private static let flags = ["-Os", "-ffreestanding", "-nostdlib", "-mgeneral-regs-only", "-mstrict-align", "-march=armv8-a+crc", "-fno-pic"]

    /// The folder of the GNU compiler, if it is installed: from Homebrew or from Arm.
    static func gnuCompiler() -> URL? {
        let arm = URL(filePath: "/Applications/ArmGNUToolchain"), versions = ((try? FileManager.default.contentsOfDirectory(atPath: arm.path)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        let folders = ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(filePath: $0) } + versions.map { arm.appending(path: "\($0)/aarch64-none-elf/bin") }
        return folders.first { FileManager.default.isExecutableFile(atPath: $0.appending(path: gnuName).path) }
    }

    func build() async throws -> Loader {
        try Task.checkCancellation()
        let manager = FileManager.default, folder = work.appending(path: ".loader-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let layout = try copySource(to: folder), separate = layout.separate.map { ($0 as NSString).deletingPathExtension + ".o" }
        let separateOptions = Self.flags.filter { $0 != "-nostdlib" } + ["-Wall", "-Wextra", "-I."] + Self.separateFlags + ["-c"]
        // All names are relative to the copy: a space in its path can't do harm then
        let options = Self.flags + ["-Wall", "-Wextra", "-I."], headOptions = ["-march=armv8-a+crc", "-I.", "-c", "-o", "head.o", Self.head]
        let loader: Data
        switch compiler {
        case .gnu(let place):
            let gcc = place.appending(path: Self.gnuName).path
            guard manager.isExecutableFile(atPath: gcc) else { throw Failure(what: "the compiler \(Self.gnuName) isn’t in “\(place.path)”.") }
            if !separate.isEmpty { try await run([gcc] + separateOptions + layout.separate, in: folder, or: "the GNU compiler found a mistake in the source.") }
            try await run([gcc] + options + ["-Wl,-T,launch.ld,--no-warn-rwx-segments,--build-id=none", "-o", "loader.elf"] + layout.compiled + separate, in: folder, or: "the GNU compiler found a mistake in the source.")
            try await run([gcc] + headOptions, in: folder, or: "the GNU compiler found a mistake in the head’s source.")
            loader = try ELFFile(read("loader.elf", in: folder)).flat()
            try Self.checkVectors(try await linkedNames(in: "loader.elf", folder))
        case .apple:
            if !separate.isEmpty { try await run(["/usr/bin/clang", "-target", "arm64-apple-none-macho"] + separateOptions + layout.separate, in: folder, or: "Apple’s compiler found a mistake in the source.") }
            try await run(["/usr/bin/clang", "-target", "arm64-apple-none-macho"] + options + ["-c"] + layout.compiled, in: folder, or: "Apple’s compiler found a mistake in the source.")
            // The part with the entries is a segment of its own, so it comes first whatever the linker does with the rest
            let objects = layout.compiled.map { ($0 as NSString).deletingPathExtension + ".o" } + separate, names = Self.bothNames(of: try await symbols(of: objects, in: folder))
            let start = String(Self.base, radix: 16), rest = String(Self.base + 0x1000, radix: 16)
            try await run(["/usr/bin/ld", "-arch", "arm64", "-preload", "-e", "_start", "-segaddr", ".text.head", "0x" + start, "-segaddr", "__TEXT", "0x" + rest] + names + ["-o", "loader.macho"] + objects, in: folder, or: "Apple’s linker couldn’t join its parts.")
            try await run(["/usr/bin/clang", "-target", "aarch64-none-elf"] + headOptions, in: folder, or: "Apple’s compiler found a mistake in the head’s source.")
            loader = try MachOFile.flat(read("loader.macho", in: folder))
            try Self.checkVectors(try await linkedNames(in: "loader.macho", folder))
        }
        let head = try ELFFile(read("head.o", in: folder)).onlyText()
        try Self.check(loader: loader)
        try Self.check(head: head)
        return Loader(binary: loader, head: head)
    }

    /// The first line that the compiler says of itself. Another version makes other bytes of the same source, and somebody may have to know later which one it was.
    func compilerVersion() async -> String {
        let program = switch compiler { case .gnu(let place): place.appending(path: Self.gnuName).path; case .apple: "/usr/bin/clang" }
        let text = try? await Command(arguments: [program, "--version"], folder: URL(filePath: "/"), environment: environment, log: log).read()
        return text.flatMap { String(decoding: $0, as: UTF8.self).split(separator: "\n").first.map(String.init) } ?? "unknown"
    }

    /// Which form of recovery.img this version reads: its pack.py says it. Nil: none, and one file has to be for all starts.
    static func recoveryForm(of source: URL) -> Int? {
        guard let script = try? String(contentsOf: source.appending(path: "pack.py"), encoding: .utf8) else { return nil }
        return script.split(separator: "\n").compactMap { $0.prefixMatch(of: /FORM = ([0-9]{1,4})\b/) }.first.flatMap { Int($0.1) }
    }

    // MARK: Source

    private func copySource(to folder: URL) throws -> Layout {
        let manager = FileManager.default
        guard let all = try? manager.subpathsOfDirectory(atPath: source.path) else { throw Failure(what: "there is no folder “\(source.path)”.") }
        // Of its other folders only what is included, such as the letters for the screen
        let files = all.filter { ["c", "h", "cpp", "hpp", "S", "ld"].contains(($0 as NSString).pathExtension) && (!$0.contains("/") || Self.isHeader($0)) && !$0.hasPrefix("test/") && !$0.hasPrefix(".") && !$0.hasPrefix("build/") }
        guard let script = try? String(contentsOf: source.appending(path: "build.sh"), encoding: .utf8) else { throw Failure(what: "its folder has no build.sh, which says how it is built.") }
        let layout = try Self.layout(of: script)
        try Self.check(files, layout) { (try? String(contentsOf: source.appending(path: $0), encoding: .utf8)) ?? "" }
        for file in files {
            let to = folder.appending(path: file)
            try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: source.appending(path: file)).write(to: to)
        }
        return layout
    }

    private static func isHeader(_ file: String) -> Bool { file.hasSuffix(".h") || file.hasSuffix(".hpp") }

    /// A file that nothing asks for may be a part of the loader or not. Leaving it out silently would be a guess.
    static func check(_ files: [String], _ layout: Layout, text: (String) -> String) throws {
        // Some come in through others: in C, and for the assembler, which goes through the same step before
        var known = Set(layout.compiled + layout.separate + [head, "launch.ld"]), open = Array(known)
        while let file = open.popLast() {
            for match in text(file).matches(of: /(?m)^[ \t]*#[ \t]*include[ \t]+"([A-Za-z0-9_]+\.(?:c|cpp|S))"/) where known.insert(String(match.1)).inserted { open.append(String(match.1)) }
        }
        let missing = known.filter { !files.contains($0) }.sorted(), others = files.filter { !isHeader($0) && !known.contains($0) }.sorted()
        guard missing.isEmpty else { throw Failure(what: "its source is incomplete: \(missing.joined(separator: ", ")) \(missing.count == 1 ? "is" : "are") missing.") }
        guard others.isEmpty else { throw Failure(what: "its source has files that its build.sh doesn’t use: \(others.joined(separator: ", ")).") }
    }

    /// The source's own script isn't run. It says which files belong to the loader, and it has to compile them just as this app does: every word of its calls has to be a known one, or the result would be another loader than its author's.
    static func layout(of script: String) throws -> Layout {
        func unknown() -> Failure { Failure(what: "its build.sh calls the compiler in another way than this version of the app knows.") }
        // The options that all calls have, and loops over some files, written out. One line only asks whether the compiler is there
        let lines = script.replacing("\\\n", with: " ").replacing("command -v \"$CC\" ", with: "").split(separator: "\n").map(String.init), shared = lines.compactMap { $0.wholeMatch(of: /how=\((.*)\)/) }.map { String($0.1) }
        guard shared.count <= 1 else { throw unknown() }
        let calls = lines.flatMap { line in
            guard let loop = line.wholeMatch(of: /for f in ([a-z0-9 ]+); do ("\$CC" [^;]*); done/) else { return [line] }
            return loop.1.split(separator: " ").map { String(loop.2).replacing("$f.", with: "\($0).") }
        }.map { $0.replacing("\"${how[@]}\"", with: shared.first ?? "") }.filter { $0.contains("\"$CC\" ") }
        guard let last = calls.last, calls.allSatisfy({ $0.hasPrefix("\"$CC\" ") }) else { throw unknown() }

        /// "$H/one.c", or "$H"/{one,stage}.c for two files.
        func names(_ word: Substring, in folder: String) -> [String]? {
            for (before, after) in [("\"$\(folder)\"/", ""), ("\"$\(folder)/", "\"")] where word.hasPrefix(before) && word.hasSuffix(after) && word.count > before.count + after.count {
                let rest = word.dropFirst(before.count).dropLast(after.count)
                guard let match = rest.wholeMatch(of: /(?:([A-Za-z0-9_]+)|\{([A-Za-z0-9_,]+)\})\.(cpp|c|S|o)/) else { return nil }
                return (match.1.map { [$0] } ?? match.2.map { $0.split(separator: ",") } ?? []).map { "\($0).\(match.3)" }
            }
            return nil
        }
        /// The files of a call, and what it makes. Warnings and the linker's options begin with -W, folders with -I.
        func take(_ call: String, options: Set<String>) throws -> (sources: [String], objects: [String], result: Substring) {
            var given = Set<String>(), sources: [String] = [], objects: [String] = [], result: Substring?, words = call.split(separator: " ").dropFirst()
            while let word = words.popFirst() {
                if word == "-o" { guard result == nil, let name = words.popFirst() else { throw unknown() }; result = name }
                else if word.hasPrefix("-") { if !["-W", "-I"].contains(word.prefix(2)) { given.insert(String(word)) } }
                // The author's linker takes them in this order, too
                else if let more = names(word, in: "H"), objects.isEmpty { sources += more }
                else if let more = names(word, in: "W") { objects += more }
                else { throw unknown() }
            }
            guard given == options else { throw Failure(what: "its build.sh gives the compiler other options than this version of the app.") }
            guard let result else { throw unknown() }
            return (sources, objects, result)
        }
        var layout = Layout()
        for call in calls.dropLast() {
            let made = try take(call, options: Set(flags + separateFlags + ["-c"]).subtracting(["-nostdlib"]))
            guard made.sources.count == 1, let file = made.sources.first, file.hasSuffix(".cpp"), made.objects.isEmpty, made.result == "\"$W/\(object(of: file))\"" else { throw unknown() }
            layout.separate.append(file)
        }
        let made = try take(last, options: Set(flags))
        layout.compiled = made.sources
        let all = (layout.compiled + layout.separate).map(object)
        guard made.objects == layout.separate.map(object), layout.compiled.first == "one.c", !layout.compiled.contains(where: { $0.hasSuffix(".cpp") || $0.hasSuffix(".o") }), Set(all).count == all.count else { throw unknown() }
        return layout
    }

    private static func object(of file: String) -> String { (file as NSString).deletingPathExtension + ".o" }

    // MARK: Names

    /// What the compiled files have, and what they look for elsewhere. Only for Apple's compiler.
    private func symbols(of objects: [String], in folder: URL) async throws -> (there: Set<String>, wanted: Set<String>) {
        let text: Data
        do { text = try await Command(arguments: ["/usr/bin/nm", "-g"] + objects, folder: folder, environment: environment, log: log).read() } catch is Command.Failure { throw Failure(what: "the names in its parts can’t be read.") }
        var there = Set<String>(), wanted = Set<String>()
        for line in text.split(separator: 0x0A).map({ String(decoding: $0, as: UTF8.self) }) {
            let words = line.split(separator: " ")
            if words.count == 2, words[0] == "U" { wanted.insert(String(words[1])) } else if words.count == 3 { there.insert(String(words[2])) }
        }
        return (there, wanted)
    }

    /// What nm says of a linked file.
    private func linkedNames(in file: String, _ folder: URL) async throws -> String {
        do { return String(decoding: try await Command(arguments: ["/usr/bin/nm", file], folder: folder, environment: environment, log: log).read(), as: UTF8.self) } catch is Command.Failure { throw Failure(what: "the names in it can’t be read.") }
    }

    /// Where the processor goes if something can't be carried out. It leaves out the lower bits of the place: elsewhere it would run something else. Older versions have none.
    static func checkVectors(_ names: String) throws {
        for match in names.matches(of: /(?m)^([0-9a-f]+) [A-Za-z] _?vectors$/) where Int(match.1, radix: 16).map({ $0 % 0x800 != 0 }) ?? true { throw Failure(what: "its table for the processor’s faults lies at a wrong place.") }
    }

    /// In C, names begin with a line for Apple's compiler, and in the assembler files they don't. So what one looks for is there under the other name.
    static func bothNames(of symbols: (there: Set<String>, wanted: Set<String>)) -> [String] {
        symbols.wanted.subtracting(symbols.there).sorted().flatMap { name in
            let other = name.hasPrefix("_") ? String(name.dropFirst()) : "_" + name
            return symbols.there.contains(other) ? ["-alias", other, name] : []
        }
    }

    private func read(_ name: String, in folder: URL) throws -> Data {
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else { throw Failure(what: "the compiler made no \(name).") }
        return data
    }

    private func run(_ arguments: [String], in folder: URL, or message: String) async throws {
        var environment = environment
        // What a compiler leaves behind when it is cancelled goes away with the folder
        environment["TMPDIR"] = folder.path
        do { try await Command(arguments: arguments, folder: folder, environment: environment, log: log).run() } catch is Command.Failure { throw Failure(what: message) }
    }

    // MARK: Result

    /// The name as it stands in a FAT folder: the loader looks for nothing else.
    static func shortName(_ name: String) -> String {
        let parts = name.uppercased().split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        return parts[0].padding(toLength: 8, withPad: " ", startingAt: 0) + (parts.count > 1 ? String(parts[1]) : "").padding(toLength: 3, withPad: " ", startingAt: 0)
    }

    /// A mistake here would show on the board as a black screen, so everything that can be seen from outside is looked at.
    static func check(loader: Data) throws {
        guard loader.count <= mostBytes else { throw Failure(what: "it has \(loader.count) bytes, and there is only room for \(mostBytes).") }
        let bytes = BinaryReader(loader)
        // Three programs begin at fixed places. All but the one for the other cores set their stack first
        var targets: Set<Int> = []
        for entry in [0x20, 0x40] {
            guard try bytes.valueForX9(at: entry) == stackEnd, try bytes.number(UInt32.self, entry + 4) == 0x9100_013F /* mov sp, x9 */ else { throw Failure(what: "its entry at 0x\(String(entry, radix: 16)) doesn’t set the stack as expected.") }
            targets.insert(try bytes.branchTarget(at: entry + 8))
        }
        targets.insert(try bytes.branchTarget(at: 0x30))
        guard targets.count == 3, targets.allSatisfy({ $0 >= 0x50 && $0 < loader.count }) else { throw Failure(what: "its entries don’t lead to three different places in it.") }
        // The note of starts has the number of its form behind its name
        for text in ["PISTAGES", "PIRECOV1", "PISTART", "[chip] error", "[drive] link"] where loader.range(of: Data(text.utf8)) == nil { throw Failure(what: "“\(text)” is missing in it, so it isn’t the loader that this version of the app knows.") }
        let names = [Loader.settingsFile, "loader.txt"].filter { loader.range(of: Data(shortName($0).utf8)) != nil }
        guard names == [Loader.settingsFile] else { throw Failure(what: "it doesn’t look for its settings in “\(Loader.settingsFile)”\(names.isEmpty ? "" : ", or not only there").") }
    }

    /// The table of the pieces comes directly behind the head, and the head finds it only by its own length.
    static func check(head: Data) throws {
        guard !head.isEmpty, head.count % 64 == 0, head.count <= 0x4000 else { throw Failure(what: "the head has \(head.count) bytes, which isn’t a multiple of 64 or is too much.") }
        let bytes = BinaryReader(head)
        guard try bytes.number(UInt32.self, 0) == 0xD503_4FDF /* msr daifset, #15 */ else { throw Failure(what: "the head doesn’t begin as expected.") }
        guard try stride(from: 4, to: 64, by: 4).contains(where: { try bytes.addressTarget(at: $0) == head.count }) else { throw Failure(what: "the head doesn’t look for its table at its end.") }
        for entry in [0x20, 0x40] {
            let address = withUnsafeBytes(of: UInt64(base + entry).littleEndian) { Data($0) }
            guard head.range(of: address) != nil else { throw Failure(what: "the head doesn’t call the loader at 0x\(String(base + entry, radix: 16)).") }
        }
    }
}

/// Numbers from a file that may be damaged: a place outside of it is an error and no crash.
nonisolated struct BinaryReader: Sendable {
    let data: Data

    init(_ data: Data) { self.data = data }

    /// Places and sizes above 2^48 don't occur, and without them no sum of a few can overflow.
    func number<T: FixedWidthInteger & UnsignedInteger>(_: T.Type, _ at: Int) throws -> Int {
        guard at >= 0, at <= data.count - MemoryLayout<T>.size else { throw LoaderBuilder.Failure(what: "a file that the compiler made ends too early.") }
        let value = T(littleEndian: data.read(T.self, at: at))
        guard value.bitWidth - value.leadingZeroBitCount <= 48 else { throw LoaderBuilder.Failure(what: "a file that the compiler made has a number that can’t be right.") }
        return Int(value)
    }

    func bytes(_ at: Int, _ count: Int) throws -> Data {
        guard at >= 0, count >= 0, count <= data.count, at <= data.count - count else { throw LoaderBuilder.Failure(what: "a file that the compiler made ends too early.") }
        return data.withUnsafeBytes { Data($0[at..<at + count]) }
    }

    // MARK: Instructions

    /// What the instruction puts into x9: either itself, or from a place nearby. Which of the two is the assembler's choice.
    func valueForX9(at: Int) throws -> Int? {
        let code = try number(UInt32.self, at)
        if code & 0xFF80_001F == 0xD280_0009 { return (code >> 5 & 0xFFFF) << (16 * (code >> 21 & 3)) }
        if code & 0xFF00_001F == 0x5800_0009 { return try number(UInt64.self, at + 4 * Self.signed(code >> 5 & 0x7FFFF, bits: 19)) }
        return nil
    }

    func branchTarget(at: Int) throws -> Int {
        let code = try number(UInt32.self, at)
        guard code >> 26 == 0b000101 else { throw LoaderBuilder.Failure(what: "its entry at 0x\(String(at, radix: 16)) isn’t as expected.") }
        return at + 4 * Self.signed(code & 0x3FF_FFFF, bits: 26)
    }

    /// The place that an ADR names.
    func addressTarget(at: Int) throws -> Int? {
        let code = try number(UInt32.self, at)
        return code & 0x9F00_0000 == 0x1000_0000 ? at + Self.signed((code >> 5 & 0x7FFFF) << 2 | code >> 29 & 3, bits: 21) : nil
    }

    private static func signed(_ value: Int, bits: Int) -> Int { value >> (bits - 1) == 0 ? value : value - (1 << bits) }
}

/// A stretch of memory that a linked program fills. What the file doesn't have of it is zero.
nonisolated struct ProgramPiece: Hashable, Sendable {
    let address: Int, size: Int, offset: Int, inFile: Int

    /// The memory as the pieces make it. Variables that begin as zero are in it as well: nobody clears them before the loader runs.
    static func flat(_ pieces: [ProgramPiece], of file: BinaryReader) throws -> Data {
        let pieces = pieces.filter { $0.size > 0 }.sorted { $0.address < $1.address }
        guard let first = pieces.first, let end = pieces.map({ $0.address + $0.size }).max(), first.address == LoaderBuilder.base else { throw LoaderBuilder.Failure(what: "it doesn’t begin at 0x\(String(LoaderBuilder.base, radix: 16)).") }
        guard end - first.address <= LoaderBuilder.mostBytes else { throw LoaderBuilder.Failure(what: "it has \(end - first.address) bytes, and there is only room for \(LoaderBuilder.mostBytes).") }
        guard zip(pieces, pieces.dropFirst()).allSatisfy({ $0.address + $0.size <= $1.address }), pieces.allSatisfy({ $0.inFile <= $0.size }) else { throw LoaderBuilder.Failure(what: "its parts lie over each other.") }
        var memory = Data(count: end - first.address)
        for piece in pieces { memory.replaceSubrange(piece.address - first.address..<piece.address - first.address + piece.inFile, with: try file.bytes(piece.offset, piece.inFile)) }
        return memory
    }
}

/// What the GNU compiler makes, and Apple's for a target without a system. Names and places as in elf.h; 64 bits, little-endian, arm64.
nonisolated struct ELFFile: Sendable {
    struct Section: Sendable { let name: String, type: Int, flags: Int, address: Int, offset: Int, size: Int, target: Int }

    private let file: BinaryReader
    /// 1: still has to be linked. 2: a program.
    private let kind: Int
    private let sections: [Section]

    init(_ data: Data) throws {
        let file = BinaryReader(data)
        guard data.starts(with: [0x7F, 0x45, 0x4C, 0x46, 2, 1]), try file.number(UInt16.self, 18) == 183 else { throw LoaderBuilder.Failure(what: "the compiler made no ELF file for arm64.") }
        let table = try file.number(UInt64.self, 40), row = try file.number(UInt16.self, 58), count = try file.number(UInt16.self, 60), namesIndex = try file.number(UInt16.self, 62)
        guard row >= 64, count > 0, namesIndex < count else { throw LoaderBuilder.Failure(what: "the ELF file has no list of its sections.") }
        let names = try file.number(UInt64.self, table + row * namesIndex + 24)
        self.file = file
        kind = try file.number(UInt16.self, 16)
        sections = try (0..<count).map { index in
            let at = table + row * index, start = try names + file.number(UInt32.self, at)
            var end = start
            while try file.number(UInt8.self, end) != 0 { end += 1 }
            return try Section(name: String(decoding: file.bytes(start, end - start), as: UTF8.self), type: file.number(UInt32.self, at + 4), flags: file.number(UInt64.self, at + 8), address: file.number(UInt64.self, at + 16),
                               offset: file.number(UInt64.self, at + 24), size: file.number(UInt64.self, at + 32), target: file.number(UInt32.self, at + 44))
        }
    }

    /// In memory at all, and not empty.
    private var loaded: [Section] { sections.filter { $0.flags & 2 != 0 && $0.size > 0 } }

    /// The linked program as it lies in memory.
    func flat() throws -> Data {
        guard kind == 2 else { throw LoaderBuilder.Failure(what: "the linker made no finished program.") }
        guard try file.number(UInt64.self, 24) == LoaderBuilder.base else { throw LoaderBuilder.Failure(what: "it doesn’t start at its first byte.") }
        // 4, 9: places that a linker or a system still has to fill in. 6: what a system would read for that. There is none
        guard !sections.contains(where: { [4, 6, 9].contains($0.type) && $0.size > 0 }) else { throw LoaderBuilder.Failure(what: "some of its addresses are still open.") }
        let table = try file.number(UInt64.self, 32), row = try file.number(UInt16.self, 54), count = try file.number(UInt16.self, 56)
        guard row >= 56 || count == 0 else { throw LoaderBuilder.Failure(what: "the ELF file’s list of segments is damaged.") }
        let pieces = try (0..<count).map { table + row * $0 }.filter { try file.number(UInt32.self, $0) == 1 }.map { at in
            guard try file.number(UInt64.self, at + 16) == file.number(UInt64.self, at + 24) else { throw LoaderBuilder.Failure(what: "a part of it lies elsewhere than where it runs.") }
            return try ProgramPiece(address: file.number(UInt64.self, at + 16), size: file.number(UInt64.self, at + 40), offset: file.number(UInt64.self, at + 8), inFile: file.number(UInt64.self, at + 32))
        }
        guard loaded.allSatisfy({ section in pieces.contains { $0.address <= section.address && section.address + section.size <= $0.address + $0.size } }) else { throw LoaderBuilder.Failure(what: "a part of it belongs to no segment.") }
        return try ProgramPiece.flat(pieces, of: file)
    }

    /// The code of a file that needs no linker, as it uses only its own places.
    func onlyText() throws -> Data {
        let texts = sections.indices.filter { sections[$0].name == ".text" }
        guard kind == 1, texts.count == 1, let index = texts.first, sections[index].type == 1 else { throw LoaderBuilder.Failure(what: "the head has no code.") }
        guard loaded.count == 1, !sections.contains(where: { [4, 9].contains($0.type) && $0.target == index && $0.size > 0 }) else { throw LoaderBuilder.Failure(what: "the head isn’t complete in itself.") }
        return try file.bytes(sections[index].offset, sections[index].size)
    }
}

/// What Apple's linker makes with -preload. Names and places as in mach-o/loader.h.
nonisolated enum MachOFile {
    static func flat(_ data: Data) throws -> Data {
        let file = BinaryReader(data)
        guard try file.number(UInt32.self, 0) == 0xFEED_FACF, try file.number(UInt32.self, 4) == 0x0100_000C, try file.number(UInt32.self, 12) == 5 else { throw LoaderBuilder.Failure(what: "Apple’s linker made no program without a system for arm64.") }
        var at = 32, pieces: [ProgramPiece] = []
        for _ in 0..<(try file.number(UInt32.self, 16)) {
            let command = try file.number(UInt32.self, at), size = try file.number(UInt32.self, at + 4)
            guard size >= 8, size % 4 == 0 else { throw LoaderBuilder.Failure(what: "the linked program’s header is damaged.") }
            switch command {
            case 0x19:   // LC_SEGMENT_64
                let address = try file.number(UInt64.self, at + 24), count = try file.number(UInt32.self, at + 64)
                guard size >= 72 + 80 * count else { throw LoaderBuilder.Failure(what: "the linked program’s header is damaged.") }
                var end = address
                for section in stride(from: at + 72, to: at + 72 + 80 * count, by: 80) {
                    let start = try file.number(UInt64.self, section + 32)
                    guard start >= address, try file.number(UInt32.self, section + 60) == 0 else { throw LoaderBuilder.Failure(what: "some of its addresses are still open.") }
                    end = max(end, try start + file.number(UInt64.self, section + 40))
                }
                // The file fills the last page; that would only make the loader longer
                pieces.append(try ProgramPiece(address: address, size: end - address, offset: file.number(UInt64.self, at + 40), inFile: min(file.number(UInt64.self, at + 48), end - address)))
            case 0x22, 0x8000_0022, 0x8000_0034:   // for dyld, which isn't there
                throw LoaderBuilder.Failure(what: "some of its addresses are still open.")
            default: break
            }
            at += size
        }
        return try ProgramPiece.flat(pieces, of: file)
    }
}

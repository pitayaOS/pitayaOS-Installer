import Foundation
import zlib

/// The words that the kernel is started with.
nonisolated struct StageArguments: Hashable, Sendable {
    /// These come first in every start.
    var common: String
    var more: [StartStage: String]

    /// Those that every start has go to the front, as the start file wants them.
    init(_ words: (StartStage) -> [String]) {
        let all = StartStage.allCases.map(words), shared = (all.first ?? []).filter { word in all.allSatisfy { $0.contains(word) } }
        self.init(common: shared.joined(separator: " "), more: Dictionary(uniqueKeysWithValues: zip(StartStage.allCases, all).map { ($0, $1.filter { !shared.contains($0) }.joined(separator: " ")) }))
    }

    init(common: String, more: [StartStage: String]) { (self.common, self.more) = (common, more) }

    /// What doesn't go together with this kernel. It would only be seen on the board, as a panic or as a system that starts without its checks. Nil: nothing.
    /// - Parameter knows: whether the kernel asks for this argument.
    /// - Parameter findsTheLibraries: KernelCollection.Contents.findsTheLibraries, and startsTheInstaller likewise.
    func problem(kernel knows: (String) -> Bool, findsTheLibraries: Bool = false, startsTheInstaller: Bool = false) -> String? {
        func has(_ word: String, _ stage: StartStage) -> Bool { line(for: stage).split(separator: " ").contains { $0 == word } }
        // With 0x9 Apple's dyld leaves out what puts the system libraries of an installed macOS in, and launchd ends at once. macOS starts twice in one start, and the kernel has to decide for each: so not even 0. planckBoot adds what the first start needs
        if let stage = [StartStage.firstStart, .macOS].first(where: { line(for: $0).contains("dyld_flags") }) { return "dyld_flags is not for an installed macOS, and \(stage) has it." }
        // This kernel looks for the libraries on the root volume. Recovery and an installed macOS have them there, but not the disk in memory that the installer's second stage runs from: without the word an older kernel stops there, and newer ones don't need it. A still older one needs it in Recovery as well
        if findsTheLibraries {
            if let stage = StartStage.allCases.first(where: { $0 != .update && line(for: $0).contains("dyld_flags") }) { return "this kernel finds the system libraries by itself, and dyld_flags for \(stage) would stop it from that." }
            if !has("dyld_flags=0x9", .update), !startsTheInstaller || line(for: .update).contains("dyld_flags") { return "the installer’s second stage needs dyld_flags=0x9, or it stops." }
        }
        // Our files in Recovery break its seal. One kernel checks it unless it is told not to, the other only if it is told to
        if knows("-unsealed_root") {
            if !has("-unsealed_root", .recovery) { return "Recovery has files of ours, and this kernel would refuse it without -unsealed_root." }
            if let stage = StartStage.allCases.first(where: { $0 != .recovery && has("-unsealed_root", $0) }) { return "-unsealed_root is for Recovery only, and \(stage) has it." }
        }
        if knows("root_seal"), has("root_seal=1", .recovery) { return "Recovery has files of ours, and with root_seal=1 this kernel would refuse it." }
        for (word, stages) in [("trust_caches", [StartStage.recovery, .firstStart, .macOS]), ("-bsdmgroot", [.firstStart, .macOS])] where knows("trust_caches") {
            let argument = word.hasPrefix("-") ? word : word + "=1"
            if let stage = stages.first(where: { !has(argument, $0) }) { return "This kernel needs \(argument) for \(stage)." }
        }
        return nil
    }

    /// As an image had them that was installed: to compare the lists with. For an installation onto an empty drive.
    /// - Parameter setup: the number of PitayaSetup's job. It does each number until it has succeeded once, and tries three times at most: after that, the next image needs a higher one. Nil if PitayaSetup isn’t in the kernel collection.
    static func standard(filmDecoder: Bool = true, graphics: Bool = true, setup: Int? = 1) -> StageArguments {
        func line(_ words: String?...) -> String { words.compactMap(\.self).joined(separator: " ") }
        // Without it the picture doesn't fill the screen
        let screen = "bcm2712-display-fill=1", metal = graphics ? "v3dmetal=2 v3dgl=1" : nil
        return StageArguments(
            common: "debug=0xa serial=3 -noprogress -v cpus=4 -no_sigsys fips_mode=0x40 amfi_get_out_of_my_way=1 amfi_allow_any_signature=1 -wdt-no-iokit dk=0 wdt=-1 vcmirror=0 bcm2712-full-clocks=1",
            more: [
                // Our changes to Recovery's disk break its seal. Only there: the installed macOS keeps its own
                .recovery: line("dyld_flags=0x9 bcm2712-display-dark=0", metal, "serial_restart=1 -unsealed_root", screen),
                .update: line("dyld_flags=0x9 -restore rd=md0", screen),
                .firstStart: screen,   // the loader adds what only this start needs
                .macOS: line("serial_restart=1", filmDecoder ? "hevc=decoder iommu=decoder" : nil, metal, screen, setup.map { "pi_setup=\($0)" }),
            ])
    }

    /// As the kernel gets them, but for what the loader adds.
    func line(for stage: StartStage) -> String { [common, more[stage] ?? ""].filter { !$0.isEmpty }.joined(separator: " ") }
}

/// macos.img, the one file that the board's firmware loads for every start. It has the kernel and the kexts already as they lie in memory, a device tree for each start, and our loader, which chooses and fills in what belongs to the board.
/// In front is a small program that copies the pieces to their places, and compares their checksums: a damaged file doesn't start.
/// Recovery and the installer's second stage can have drivers of their own. Then macos.img is for the installed macOS alone, and beside it lies recovery.img, which the loader reads only for those two and lays over the other.
nonisolated struct StartImage: Sendable {
    /// Which starts a file is for.
    enum Part: Hashable, Sendable {
        case whole, macOS, recovery

        var stages: [StartStage] {
            switch self {
            case .whole: StartStage.allCases
            case .macOS: [.firstStart, .macOS]
            case .recovery: [.recovery, .update]
            }
        }
    }

    let collection: Data
    /// That of Recovery and the installer's second stage. Nil: the one for all, in one file.
    var recoveryCollection: Data? = nil
    let loader: Loader
    /// The board's public device trees for Recovery, the update and macOS, as they come from their project.
    let trees: [StartStage: DeviceTree]
    let arguments: StageArguments
    let build: String
    var time: Date = Date()
    /// False leaves out the second of RP1's USB controllers.
    var bothUSBControllers = true
    /// Our own programs that macOS takes although Apple hasn't signed them: TrustedList. The loader hands it to the kernel beside Apple's lists.
    var ownPrograms: Data? = nil
    var hasCardSlot = false
    /// A higher one than the last has PitayaSetup install its package on a macOS that is set up already.
    var setupNumber = SetupPackage.jobNumber
    /// Both kernels have to know it: an installation goes from one to the other.
    private var hasProgressMeter: Bool {
        let name = Data("\(StageTrees.meterNames[0])\0".utf8)
        return [collection, recoveryCollection].compactMap(\.self).allSatisfy { $0.range(of: name) != nil }
    }

    /// A driver says it with the name of the property that it reads. Its version doesn't tell.
    private var hasTextStart: Bool { loader.binary.range(of: Data(StageTrees.textStart.utf8)) != nil }
    private var hasEarlyPicture: Bool { collection.range(of: Data("\(StageTrees.earlyPicture)\0".utf8)) != nil }

    /// For Apple's start page.
    var macOSVersion: String? = nil

    struct Failure: LocalizedError { let errorDescription: String? }

    /// What a finished file says about itself.
    struct Contents: Sendable {
        let part: Part
        let build: String
        /// The common ones, and those of each start.
        let arguments: StageArguments
        /// Recovery's, the update's and macOS's, as far as they are in it. The first start uses macOS's.
        let trees: [StartStage: DeviceTree]
        /// The kernel and the kexts by identifier, such as com.apple.kernel.
        let kexts: [String: UUID]
        /// When it was made.
        let time: Date
        /// The loader has zeros at its end, up to a multiple of 32 bytes. recovery.img has none, and here it is empty.
        let loader: Loader
        let pieces: [Piece]
        let ownPrograms: Data?
    }

    struct Piece: Hashable, Sendable {
        let start: Int
        let size: Int
        /// Where it lies in the file.
        let offset: Int
        let checksum: UInt32
        var end: Int { start + size }
    }

    // MARK: Places in memory

    /// The loader and the program in front of it are built for these.
    static let loaderStart = 0x4100_0000, loaderLimit = 0x70000
    /// The kernel keeps the text of a panic there.
    static let panicLogStart = 0x42F8_0000
    static let memoryStart = 0x4300_0000
    /// The collection begins one page behind the start.
    private static let page = 0x4000
    private static let listsSize = 0x100000, policySize = 0x4000
    /// With the boot arguments nearer to the start than this, the kernel stays silent.
    private static let argumentsDistance = 0x400_0000
    /// Far more than any collection takes. The loader puts Recovery's disk of 1.6 GB behind it, and that has to end below 0xC0000000, where it works itself.
    private static let largest = 0x1000_0000

    private static let magic = Data("MACOSIMG".utf8), tableMagic = Data("PISTAGES".utf8), recoveryMagic = Data("PLANCKRC".utf8)
    /// Of recovery.img. The loader refuses any other than the one it was made for.
    static let form = 2
    private static let recoveryHead = 64
    /// The loader has room for so many bytes of recovery.img, and works itself above this place.
    private static let largestRecovery = 0x1000_0000, recoveryLimit = 0xC000_0000 - 0x100_4000
    /// Stands in the loader, and says that it and the program in front of it hand over in the way that a second file needs.
    private static let agreement = Data("planckB2".utf8), agreementPlace = 0x18
    private static let filePage = 4096, block = 0x10000, longestRun = 0x100000
    /// In the page of the boot arguments.
    private static let commonPlace = 108, commonSize = 1024, tablePlace = 0x800, wordsPlace = 0x800 + 56, wordsSize = 256, buildPlace = 0x800 + 56 + 4 * 256, buildSize = 16, numberPlace = 0x800 + 56 + 4 * 256 + 16

    private static func up(_ value: Int, to multiple: Int = page) -> Int { (value + multiple - 1) / multiple * multiple }
    private static func isZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let first = bytes.baseAddress, !bytes.isEmpty else { return true }
        return bytes[0] == 0 && memcmp(first, first + 1, bytes.count - 1) == 0   // each byte is as the one before it
    }
    private static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 { UInt32(truncatingIfNeeded: crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)) }
    private static func bytes(_ values: [Int]) -> Data { values.withUnsafeBytes { Data($0) } }

    // MARK: Making

    func contents() throws -> Data {
        try contents { try StageTrees(trees: trees, rooms: $1, time: time, bothUSBControllers: bothUSBControllers, hasCardSlot: hasCardSlot, setupNumber: ownPrograms.map { _ in setupNumber }, macOSVersion: macOSVersion, hasPasswordPage: PasswordPage.isKnown(to: collection), hasProgressMeter: hasProgressMeter, hasEarlyPicture: hasEarlyPicture, hasTextStart: hasTextStart).tree(for: $0).contents() }
    }

    /// recovery.img. Nil if one file is for all.
    func recoveryContents() throws -> Data? {
        guard let recoveryCollection else { return nil }
        guard loader.binary.count > 0x20, loader.binary.dropFirst(Self.agreementPlace).starts(with: Self.agreement) else { throw Self.unmade("this version of planckBoot doesn’t read a second file.") }
        let laid = try layOut(recoveryCollection, for: .recovery) { try StageTrees(trees: trees, rooms: $1, time: time, bothUSBControllers: bothUSBControllers, hasCardSlot: hasCardSlot, setupNumber: ownPrograms.map { _ in setupNumber }, macOSVersion: macOSVersion, hasPasswordPage: PasswordPage.isKnown(to: collection), hasProgressMeter: hasProgressMeter, hasEarlyPicture: hasEarlyPicture, hasTextStart: hasTextStart).tree(for: $0).contents() }
        return try packRecovery(laid.memory, entry: laid.entry, arguments: laid.arguments)
    }

    /// macos.img, with other trees than those from the public one.
    func contents(trees: (StartStage, StageTrees.Rooms) throws -> Data) throws -> Data {
        var laid = try layOut(collection, for: recoveryCollection == nil ? .whole : .macOS, trees: trees)
        // The file's own number: the loader gives a file up after some failed starts, and with another number it begins to count anew. Of the memory with zeros in this place, and then of the loader
        let number = laid.memory.withUnsafeBytes { memory in loader.binary.withUnsafeBytes { crc32_z(crc32_z(0, memory.bindMemory(to: UInt8.self).baseAddress, memory.count), $0.bindMemory(to: UInt8.self).baseAddress, $0.count) } }
        laid.memory.write(UInt32(truncatingIfNeeded: number), at: laid.arguments - Self.memoryStart + Self.numberPlace)
        return try pack(laid.memory, entry: laid.entry, arguments: laid.arguments)
    }

    /// The kernel's memory as it is when it starts.
    private func layOut(_ collection: Data, for part: Part, trees: (StartStage, StageTrees.Rooms) throws -> Data) throws -> (memory: Data, entry: Int, arguments: Int) {
        try checkInput()
        let kernel = try Collection(collection), hasMacOS = part != .recovery
        // Only macOS has lists of trusted programs and a policy
        let lists = Self.up(Self.page + kernel.size), policy = lists + (hasMacOS ? Self.listsSize : 0), nothing = policy + (hasMacOS ? Self.policySize : 0)
        func range(_ start: Int, _ size: Int) -> Range<Int> { hasMacOS ? Self.memoryStart + start..<Self.memoryStart + start + size : 0..<0 }
        let rooms = StageTrees.Rooms(trustedPrograms: range(lists, Self.listsSize), policy: range(policy, Self.policySize), nothing: Self.memoryStart + nothing)

        var end = nothing + Self.page
        let placed: [(start: Int, data: Data)?] = try StageTrees.stages.map { stage in
            guard part.stages.contains(stage) else { return nil }
            let data = try trees(stage, rooms), start = end
            end = Self.up(end + data.count)
            return (start, data)
        }
        let page = max(end, Self.argumentsDistance)
        guard page + Self.page <= Self.largest else { throw Self.unmade("its parts are too large.") }
        var memory = Data(count: page + Self.page)
        try memory.withUnsafeMutableBytes { memory in
            try kernel.spread(collection, into: UnsafeMutableRawBufferPointer(rebasing: memory[Self.page...]))
            if hasMacOS, let ownPrograms { UnsafeMutableRawBufferPointer(rebasing: memory[(policy - TrustedList.room)...]).copyBytes(from: ownPrograms) }
            for (start, data) in placed.compactMap(\.self) { UnsafeMutableRawBufferPointer(rebasing: memory[start...]).copyBytes(from: data) }
            UnsafeMutableRawBufferPointer(rebasing: memory[page...]).copyBytes(from: bootPage(at: page, virtualStart: kernel.virtualStart, trees: placed.map { $0.map { ($0.start, $0.data.count) } }, for: part))
        }
        try Task.checkCancellation()
        return (memory, Self.memoryStart + Self.page + kernel.entry, Self.memoryStart + page)
    }

    private func checkInput() throws {
        guard loader.binary.count >= 0x80, Self.up(loader.binary.count, to: 32) < Self.loaderLimit else { throw Self.unmade("the loader hasn’t the right size.") }
        guard !loader.head.isEmpty, loader.head.count % 64 == 0 else { throw Self.unmade("the program in front of the loader hasn’t the right size.") }
        func isText(_ text: String) -> Bool { text.utf8.allSatisfy { (0x20...0x7E).contains($0) } }
        if let ownPrograms, !TrustedList.isRight(ownPrograms) { throw Self.unmade("the list of trusted programs isn’t right.") }
        guard isText(build), !build.isEmpty, build.utf8.count < Self.buildSize else { throw Self.unmade("“\(build)” isn’t a build of macOS.") }
        for stage in StartStage.allCases {
            let more = arguments.more[stage] ?? ""
            guard isText(arguments.common), isText(more) else { throw Self.unmade("the kernel’s arguments may only have plain letters, numbers and signs.") }
            // The loader adds those of the board's settings, and the kernel takes 1023 in all
            guard more.utf8.count < Self.wordsSize, arguments.common.utf8.count + 1 + more.utf8.count < 900 else { throw Self.unmade("the kernel’s arguments are too long.") }
        }
    }

    /// The kernel's boot_args, and behind them the loader's table.
    private func bootPage(at place: Int, virtualStart: UInt64, trees: [(start: Int, size: Int)?], for part: Part) -> Data {
        var page = Data(count: Self.page)
        func put(_ data: Data, at offset: Int) { page.replaceSubrange(offset..<offset + data.count, with: data) }
        page.write(UInt16(2), at: 0)
        page.write(UInt16(2), at: 2)
        page.write(virtualStart, at: 8)
        // The size of the memory stays 0 for the loader. Then comes the first free place behind all of this
        put(Self.bytes([Self.memoryStart, 0, Self.memoryStart + place + Self.page]), at: 16)
        // The screen, in case that the firmware names none: address, display, bytes in a row, width, height, bits
        put(Self.bytes([0x3F40_0000, 0, 7680, 1920, 1080, 32]), at: 40)
        if let tree = trees.compactMap(\.self).last {
            page.write(virtualStart &+ UInt64(tree.start), at: 96)
            page.write(UInt32(tree.size), at: 104)
        }
        put(Data(arguments.common.utf8), at: Self.commonPlace)
        put(Self.tableMagic + Self.bytes(trees.flatMap { tree in tree.map { [Self.memoryStart + $0.start, $0.size] } ?? [0, 0] }), at: Self.tablePlace)
        for stage in part.stages { put(Data((arguments.more[stage] ?? "").utf8), at: Self.wordsPlace + stage.rawValue * Self.wordsSize) }
        put(Data(build.utf8), at: Self.buildPlace)
        return page
    }

    /// What isn't only zeros, and the gaps between, which have to be cleared.
    private static func runs(of memory: Data) -> (runs: [Range<Int>], gaps: [Range<Int>]) {
        var runs: [Range<Int>] = []
        memory.withUnsafeBytes { memory in
            for start in stride(from: 0, to: memory.count, by: block) {
                let end = min(start + block, memory.count)
                if isZero(UnsafeRawBufferPointer(rebasing: memory[start..<end])) { continue }
                if let last = runs.last, last.upperBound == start, last.count < longestRun { runs[runs.count - 1] = last.lowerBound..<end } else { runs.append(start..<end) }
            }
        }
        var gaps: [Range<Int>] = [], cleared = 0
        for run in runs + [memory.count..<memory.count] {
            if run.lowerBound > cleared { gaps.append(memoryStart + cleared..<memoryStart + run.lowerBound) }
            cleared = run.upperBound
        }
        return (runs, gaps)
    }

    /// recovery.img: a head of 64 bytes, a row for each piece, the gaps, and the pieces. The loader compares every checksum before it gives up what macos.img has laid there.
    private func packRecovery(_ memory: Data, entry: Int, arguments: Int) throws -> Data {
        let (runs, gaps) = Self.runs(of: memory), first = Self.up(Self.recoveryHead + 32 * runs.count + 16 * gaps.count, to: Self.filePage)
        var file = Data(count: first + runs.reduce(0) { $0 + Self.up($1.count, to: Self.filePage) }), offset = first, rows = Data()
        try file.withUnsafeMutableBytes { file in
            try memory.withUnsafeBytes { memory in
                for run in runs {
                    try Task.checkCancellation()
                    let piece = UnsafeRawBufferPointer(rebasing: memory[run])
                    UnsafeMutableRawBufferPointer(rebasing: file[offset...]).copyMemory(from: piece)
                    rows.append(Self.bytes([Self.memoryStart + run.lowerBound, offset, piece.count, Int(Self.checksum(piece))]))
                    offset = Self.up(offset + piece.count, to: Self.filePage)
                }
            }
        }
        rows.append(Self.bytes(gaps.flatMap { [$0.lowerBound, $0.upperBound] }))
        var head = Self.recoveryMagic + Data(count: Self.recoveryHead - Self.recoveryMagic.count)
        for (index, count) in [Self.form, runs.count, gaps.count].enumerated() { head.write(UInt32(count), at: 8 + 4 * index) }
        head.replaceSubrange(24..<56, with: Self.bytes([entry, arguments, arguments + Self.page, file.count]))
        // Of the head and the rows, with zeros in its own place
        head.write((head + rows).withUnsafeBytes { Self.checksum($0) }, at: 20)
        file.replaceSubrange(0..<head.count + rows.count, with: head + rows)
        guard file.count <= Self.largestRecovery, arguments + Self.page <= Self.recoveryLimit else { throw Self.unmade("Recovery’s drivers are too large.") }
        return file
    }

    /// Leaves out what is only zeros: the program in front clears it.
    private func pack(_ memory: Data, entry: Int, arguments: Int) throws -> Data {
        let (runs, others) = Self.runs(of: memory), gaps = [Self.panicLogStart..<Self.memoryStart] + others
        let loader = loader.binary + Data(count: -self.loader.binary.count & 31)
        let first = Self.up(self.loader.head.count + 32 + 32 * (runs.count + 1) + 16 * gaps.count, to: Self.filePage)
        var table = self.loader.head + Self.magic
        for count in [runs.count + 1, gaps.count] { withUnsafeBytes(of: UInt32(count)) { table.append(contentsOf: $0) } }
        table.append(Self.bytes([entry, arguments]))
        var file = Data(count: first + Self.up(loader.count, to: Self.filePage) + runs.reduce(0) { $0 + Self.up($1.count, to: Self.filePage) }), offset = first
        try file.withUnsafeMutableBytes { file in
            func add(_ piece: UnsafeRawBufferPointer, to start: Int) throws {
                try Task.checkCancellation()
                UnsafeMutableRawBufferPointer(rebasing: file[offset...]).copyMemory(from: piece)
                table.append(Self.bytes([start, offset, piece.count, Int(Self.checksum(piece))]))
                offset = Self.up(offset + piece.count, to: Self.filePage)
            }
            try loader.withUnsafeBytes { try add($0, to: Self.loaderStart) }
            try memory.withUnsafeBytes { memory in for run in runs { try add(UnsafeRawBufferPointer(rebasing: memory[run]), to: Self.memoryStart + run.lowerBound) } }
            table.append(Self.bytes(gaps.flatMap { [$0.lowerBound, $0.upperBound] }))
            file.copyBytes(from: table)
        }
        return file
    }

    private static func unmade(_ what: String) -> Failure { Failure(errorDescription: "The start image can’t be made: \(what)") }

    // MARK: Reading back

    /// Reads a finished file as the program in front, the loader and the kernel do, and looks at everything that they rely on.
    static func check(_ image: Data) throws -> Contents {
        let image = image.startIndex == 0 ? image : Data(image)
        let (header, entry, arguments, pieces, gaps) = try table(of: image)
        // Every place in memory is written once: what is left out would keep what was there before
        guard let loader = pieces.first, loader.start == loaderStart, loader.size < loaderLimit, gaps.contains(panicLogStart..<memoryStart) else { throw damaged("the loader isn’t its first piece.") }
        let memory = try memory(of: image, tableEnd: header + 32 + 32 * pieces.count + 16 * gaps.count, pieces: pieces, laid: pieces.dropFirst(), gaps: gaps, from: panicLogStart, arguments: arguments)
        return try contents(of: memory, entry: entry, loader: Loader(binary: image.subdata(in: loader.offset..<loader.offset + loader.size), head: image.subdata(in: 0..<header)), pieces: pieces, isRecovery: false)
    }

    /// The same for recovery.img, as the loader reads it.
    static func checkRecovery(_ image: Data) throws -> Contents {
        let image = image.startIndex == 0 ? image : Data(image)
        guard image.count >= recoveryHead, image.prefix(8) == recoveryMagic else { throw damaged("recovery.img has no head.") }
        guard image.read(UInt32.self, at: 8) == UInt32(form) else { throw damaged("recovery.img has another form.") }
        let pieceCount = Int(image.read(UInt32.self, at: 12)), gapCount = Int(image.read(UInt32.self, at: 16)), end = recoveryHead + 32 * pieceCount + 16 * gapCount
        // No more than the loader takes
        guard 1...4096 ~= pieceCount, 0...4096 ~= gapCount, end <= image.count, image[56..<recoveryHead].allSatisfy({ $0 == 0 }) else { throw damaged("the table of recovery.img doesn’t fit.") }
        var head = image.subdata(in: 0..<end)
        head.write(UInt32(0), at: 20)
        guard head.withUnsafeBytes({ checksum($0) }) == image.read(UInt32.self, at: 20) else { throw damaged("the checksum of recovery.img’s table is wrong.") }
        let entry = try number(image, 24), arguments = try number(image, 32)
        guard try number(image, 40) == arguments + page, try number(image, 48) == image.count else { throw damaged("recovery.img hasn’t the right length.") }
        let (pieces, gaps) = try rows(of: image, at: recoveryHead, pieceCount, gapCount)
        let memory = try memory(of: image, tableEnd: end, pieces: pieces, laid: pieces[...], gaps: gaps, from: memoryStart, arguments: arguments)
        return try contents(of: memory, entry: entry, loader: Loader(binary: Data(), head: Data()), pieces: pieces, isRecovery: true)
    }

    /// The kernel's memory, put together from the pieces.
    private static func memory(of image: Data, tableEnd: Int, pieces: [Piece], laid: ArraySlice<Piece>, gaps: [Range<Int>], from start: Int, arguments: Int) throws -> Data {
        let first = up(tableEnd, to: filePage)
        // One behind the other in the file, and nothing unknown between them
        var offset = first, unused = [tableEnd..<first]
        for (number, piece) in pieces.enumerated() {
            guard piece.size > 0, piece.size % 32 == 0, piece.size <= largest, piece.offset == offset, piece.size <= image.count - offset else { throw damaged("piece \(number) doesn’t lie where it should.") }
            offset = up(piece.offset + piece.size, to: filePage)
            unused.append(piece.offset + piece.size..<min(offset, image.count))
        }
        guard offset == image.count else { throw damaged("it hasn’t the right length.") }
        try image.withUnsafeBytes { image in
            for (number, piece) in pieces.enumerated() {
                try Task.checkCancellation()
                guard checksum(UnsafeRawBufferPointer(rebasing: image[piece.offset..<piece.offset + piece.size])) == piece.checksum else { throw damaged("the checksum of piece \(number) is wrong.") }
            }
            for range in unused where !isZero(UnsafeRawBufferPointer(rebasing: image[range])) { throw damaged("there is something between its pieces.") }
        }

        var end = start
        for range in (laid.map { $0.start..<$0.end } + gaps).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound == end, range.lowerBound % 32 == 0, range.upperBound % 32 == 0 else { throw damaged("its pieces don’t fit together at \(hex(min(end, range.lowerBound))).") }
            end = range.upperBound
        }
        guard end - memoryStart >= argumentsDistance + page, end - memoryStart <= largest, end % page == 0, arguments == end - page else { throw damaged("the kernel’s arguments don’t lie at its end.") }

        var memory = Data(count: end - memoryStart)
        memory.withUnsafeMutableBytes { memory in
            image.withUnsafeBytes { image in
                for piece in laid { UnsafeMutableRawBufferPointer(rebasing: memory[(piece.start - memoryStart)...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: image[piece.offset..<piece.offset + piece.size])) }
            }
        }
        try Task.checkCancellation()
        return memory
    }

    private static func table(of image: Data) throws -> (header: Int, entry: Int, arguments: Int, pieces: [Piece], gaps: [Range<Int>]) {
        // The program in front is as long as it likes to be, in steps of 64 bytes
        guard let header = stride(from: 64, to: min(image.count - 32, 0x10000), by: 64).first(where: { image[$0..<$0 + 8] == magic }) else { throw damaged("it has no table.") }
        let pieceCount = Int(image.read(UInt32.self, at: header + 8)), gapCount = Int(image.read(UInt32.self, at: header + 12))
        guard 1...0x10000 ~= pieceCount, 1...0x10000 ~= gapCount, header + 32 + 32 * pieceCount + 16 * gapCount <= image.count else { throw damaged("its table doesn’t fit.") }
        let (pieces, gaps) = try rows(of: image, at: header + 32, pieceCount, gapCount)
        return (header, try number(image, header + 16), try number(image, header + 24), pieces, gaps)
    }

    /// Everything in the tables is below 4 GB. So nothing can overflow afterwards.
    private static func number(_ image: Data, _ at: Int) throws -> Int {
        let value = image.read(UInt64.self, at: at)
        guard value <= UInt32.max else { throw damaged("a number in its table is too large.") }
        return Int(value)
    }

    private static func rows(of image: Data, at place: Int, _ pieceCount: Int, _ gapCount: Int) throws -> (pieces: [Piece], gaps: [Range<Int>]) {
        let pieces = try (0..<pieceCount).map { index in
            let at = place + 32 * index
            return Piece(start: try number(image, at), size: try number(image, at + 16), offset: try number(image, at + 8), checksum: UInt32(try number(image, at + 24)))
        }
        let gaps = try (0..<gapCount).map { index in
            let at = place + 32 * pieceCount + 16 * index, start = try number(image, at), end = try number(image, at + 8)
            guard start < end else { throw damaged("a gap ends before it begins.") }
            return start..<end
        }
        return (pieces, gaps)
    }

    private static func contents(of memory: Data, entry: Int, loader: Loader, pieces: [Piece], isRecovery: Bool) throws -> Contents {
        let args = memory.count - page
        func word(_ at: Int) -> UInt64 { memory.read(UInt64.self, at: args + at) }
        func text(_ at: Int, _ size: Int) throws -> String {
            let field = memory.subdata(in: args + at..<args + at + size), text = field.prefix { $0 != 0 }
            guard text.count < size, text.allSatisfy({ (0x20...0x7E).contains($0) }), field.dropFirst(text.count).allSatisfy({ $0 == 0 }) else { throw damaged("the kernel’s arguments can’t be read.") }
            return String(decoding: text, as: UTF8.self)
        }
        let spread = memory.subdata(in: page..<args), kernel = try Collection(spread, isSpread: true)
        guard memory.read(UInt32.self, at: args) == 0x0002_0002, word(8) == kernel.virtualStart, word(16) == UInt64(memoryStart), word(24) == 0, word(32) == UInt64(memoryStart + memory.count) else { throw damaged("the kernel’s arguments aren’t as expected.") }
        guard memory.subdata(in: args + tablePlace..<args + tablePlace + 8) == tableMagic else { throw damaged("the loader’s table is missing.") }
        guard entry == memoryStart + page + kernel.entry else { throw damaged("the kernel doesn’t begin where its table says.") }
        var end = page + kernel.size, trees: [StartStage: DeviceTree] = [:], places: [Range<Int>] = []
        for (index, stage) in StageTrees.stages.enumerated() {
            let start = word(tablePlace + 8 + 16 * index), size = word(tablePlace + 16 + 16 * index)
            // That of a start that the other file is for
            if start == 0, size == 0 { continue }
            guard start >= UInt64(memoryStart + end), start % UInt64(page) == 0, start < UInt64(memoryStart + args), size <= UInt64(memoryStart + args) - start else { throw damaged("a device tree doesn’t lie where it should.") }
            let range = Int(start) - memoryStart..<Int(start + size) - memoryStart, tree = try DeviceTree(memory.subdata(in: range))
            try StageTrees.check(tree)
            (trees[stage], end) = (tree, range.upperBound)
            places.append(range)
        }
        guard let part = [Part.whole, .macOS, .recovery].first(where: { part in Set(trees.keys) == Set(StageTrees.stages.filter(part.stages.contains)) }), (part == .recovery) == isRecovery else { throw damaged("the device trees of some starts are missing.") }
        guard let last = StageTrees.stages.compactMap({ trees[$0] }).last, let place = places.last, word(96) == kernel.virtualStart &+ UInt64(place.lowerBound), memory.read(UInt32.self, at: args + 104) == UInt32(place.count) else { throw damaged("the kernel’s arguments name another device tree.") }

        // The loader's rooms lie between the kernel and the trees, and are empty, but for our own list at the end of the one for lists
        end = page + kernel.size
        var ownPrograms: Data?
        for (path, property, sizes) in part == .recovery ? [] : [("chosen/memory-map", "TrustCache", 0x80000...0x400000), ("chosen/boot-object-manifests", "lpol", policySize...policySize)] {
            guard let value = last.node(path)?[property], value.count == 16 else { throw damaged("macOS’s device tree has no “\(property)”.") }
            let start = value.read(UInt64.self, at: 0), size = value.read(UInt64.self, at: 8)
            guard start >= UInt64(memoryStart + end), start % UInt64(page) == 0, start < UInt64(memoryStart + places[0].lowerBound), sizes.contains(Int(clamping: size)), size <= UInt64(memoryStart + places[0].lowerBound) - start else { throw damaged("the room for “\(property)” doesn’t lie where it should.") }
            let range = Int(start) - memoryStart..<Int(start + size) - memoryStart
            var empty = range
            if property == "TrustCache" {
                let own = range.upperBound - TrustedList.room, count = Int(memory.read(UInt32.self, at: own + 20).littleEndian)
                if memory.read(UInt32.self, at: own) != 0 {
                    guard count <= TrustedList.most, TrustedList.isRight(memory.subdata(in: own..<own + 24 + 24 * count)), memory.withUnsafeBytes({ isZero(UnsafeRawBufferPointer(rebasing: $0[own + 24 + 24 * count..<range.upperBound])) }) else {
                        throw damaged("the list of trusted programs isn’t right.")
                    }
                    ownPrograms = memory.subdata(in: own..<own + 24 + 24 * count)
                    empty = range.lowerBound..<own
                }
            }
            guard memory.withUnsafeBytes({ isZero(UnsafeRawBufferPointer(rebasing: $0[empty])) }) else { throw damaged("the room for “\(property)” isn’t empty.") }
            end = range.upperBound
        }
        // Recovery's list has no length yet, but the kernel looks at its place
        let none = part == .macOS ? bytes([memoryStart + end, 0]) : trees[.recovery]?.node("chosen/memory-map")?["TrustCache"]
        guard let none, none.count == 16, none.read(UInt64.self, at: 8) == 0, none.read(UInt64.self, at: 0) == UInt64(memoryStart + end),
              memory.withUnsafeBytes({ isZero(UnsafeRawBufferPointer(rebasing: $0[end..<end + page])) }) else { throw damaged("Recovery’s device tree has no place for lists of trusted programs.") }
        guard let time = last.node("chosen")?["utc-time"], time.count == 8 else { throw damaged("the device tree has no time.") }

        let more = try StartStage.allCases.map { ($0, try text(wordsPlace + $0.rawValue * wordsSize, wordsSize)) }
        guard more.allSatisfy({ part.stages.contains($0.0) || $0.1.isEmpty }) else { throw damaged("it has arguments for a start that the other file is for.") }
        return Contents(part: part, build: try text(buildPlace, buildSize), arguments: StageArguments(common: try text(commonPlace, commonSize), more: Dictionary(uniqueKeysWithValues: more.filter { part.stages.contains($0.0) })), trees: trees,
                        kexts: try kernel.identifiers(in: spread), time: Date(timeIntervalSince1970: Double(time.read(UInt64.self, at: 0))), loader: loader, pieces: pieces, ownPrograms: ownPrograms)
    }

    private static func damaged(_ what: String) -> Failure { Failure(errorDescription: "The start image is damaged: \(what)") }
    private static func hex(_ value: Int) -> String { "0x" + String(value, radix: 16) }
}

// MARK: - The kernel collection

private nonisolated extension StartImage {
    /// The kernel and its kexts, one Mach-O file made of many. In memory its segments lie at other distances than in the file.
    /// The kernel itself corrects the addresses in it, so nothing is changed here.
    struct Collection {
        private struct Segment {
            /// From the collection's beginning in memory.
            let place: Int
            let size: Int
            let offset: Int
            let length: Int
        }

        private let segments: [Segment]
        private let start: UInt64
        /// The kernel's own address for the place where its memory begins. The collection decides it.
        var virtualStart: UInt64 { start &- UInt64(StartImage.page) }
        /// In memory.
        let size: Int
        let entry: Int

        /// - Parameter isSpread: `data` is the collection as it lies in memory, and perhaps more behind it.
        init(_ data: Data, isSpread: Bool = false) throws {
            var found: [(address: UInt64, size: UInt64, offset: UInt64, length: UInt64)] = [], entry: UInt64?
            for (command, at, size) in try Self.commands(in: data, at: 0, types: [2, 12]) {
                if command == 0x19 {   // LC_SEGMENT_64
                    guard size >= 72 else { throw Self.unusable }
                    found.append((data.read(UInt64.self, at: at + 24), data.read(UInt64.self, at: at + 32), data.read(UInt64.self, at: at + 40), data.read(UInt64.self, at: at + 48)))
                } else if command == 5 {   // LC_UNIXTHREAD: all registers, and the program counter among them
                    guard size >= 280 else { throw Self.unusable }
                    entry = data.read(UInt64.self, at: at + 272)
                }
            }
            guard let start = found.first(where: { $0.offset == 0 && $0.length != 0 })?.address, let entry else { throw Self.unusable }
            // The kernel maps itself in steps of 32 MB: both kinds of addresses have to be equal within one
            guard (start &- UInt64(StartImage.page) &- UInt64(StartImage.memoryStart)) % 0x200_0000 == 0 else { throw StartImage.Failure(errorDescription: "The kernel collection is made for another place in memory.") }
            let limit = UInt64(StartImage.largest)
            segments = try found.filter { $0.size != 0 }.map { segment in
                let place = segment.address &- start
                guard place <= limit, segment.size <= limit, segment.length <= segment.size, segment.offset <= limit * 2, isSpread || segment.offset + segment.length <= UInt64(data.count) else { throw Self.unusable }
                return Segment(place: Int(place), size: Int(segment.size), offset: Int(segment.offset), length: Int(segment.length))
            }.sorted { $0.place < $1.place }
            guard zip(segments, segments.dropFirst()).allSatisfy({ $0.place + $0.size <= $1.place }), let last = segments.last else { throw Self.unusable }
            (self.start, size) = (start, last.place + last.size)
            guard entry &- start < UInt64(size), entry % 4 == 0, !isSpread || size <= data.count else { throw Self.unusable }
            self.entry = Int(entry &- start)
        }

        func spread(_ data: Data, into memory: UnsafeMutableRawBufferPointer) throws {
            try data.withUnsafeBytes { data in
                for segment in segments {
                    try Task.checkCancellation()
                    UnsafeMutableRawBufferPointer(rebasing: memory[segment.place...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: data[segment.offset..<segment.offset + segment.length]))
                }
            }
        }

        /// From the collection as it lies in memory: the UUID that each part got when it was linked.
        func identifiers(in memory: Data) throws -> [String: UUID] {
            var found: [String: UUID] = [:]
            for (command, at, size) in try Self.commands(in: memory, at: 0, types: [2, 12]) where command == 0x8000_0035 {   // LC_FILESET_ENTRY
                guard size > 32 else { throw Self.unusable }
                let place = memory.read(UInt64.self, at: at + 8) &- start, name = Int(memory.read(UInt32.self, at: at + 24))
                guard place < UInt64(self.size), 32..<size ~= name else { throw Self.unusable }
                let identifier = String(decoding: memory.subdata(in: at + name..<at + size).prefix { $0 != 0 }, as: UTF8.self)
                for (command, at, size) in try Self.commands(in: memory, at: Int(place), types: nil) where command == 0x1B && size >= 24 {   // LC_UUID
                    found[identifier] = memory.subdata(in: at + 8..<at + 24).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
                }
                guard found[identifier] != nil else { throw StartImage.Failure(errorDescription: "“\(identifier)” in the kernel collection has no UUID.") }
            }
            return found
        }

        /// The load commands of the Mach-O file at this place.
        private static func commands(in data: Data, at start: Int, types: Set<UInt32>?) throws -> [(command: UInt32, at: Int, size: Int)] {
            guard start <= data.count - 32, data.read(UInt32.self, at: start) == 0xFEED_FACF, data.read(UInt32.self, at: start + 4) == 0x0100_000C, types?.contains(data.read(UInt32.self, at: start + 12)) ?? true else { throw unusable }
            var at = start + 32, commands: [(UInt32, Int, Int)] = []
            for _ in 0..<data.read(UInt32.self, at: start + 16) {
                guard at <= data.count - 8 else { throw unusable }
                let size = Int(data.read(UInt32.self, at: at + 4))
                guard size >= 8, size <= data.count - at else { throw unusable }
                commands.append((data.read(UInt32.self, at: at), at, size))
                at += size
            }
            return commands
        }

        private static var unusable: StartImage.Failure { StartImage.Failure(errorDescription: "The kernel collection is damaged, or isn’t one for this board.") }
    }
}

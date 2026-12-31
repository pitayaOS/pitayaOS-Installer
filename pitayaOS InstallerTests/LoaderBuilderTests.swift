import Foundation
import Testing
@testable import pitayaOS_Installer

/// All with a loader that is made up: it has the same shape as planckBoot, and does nothing.
struct LoaderBuilderTests {
    private func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private func words(_ words: UInt32...) -> Data { words.reduce(into: Data()) { $0 += bytes($1) } }

    // MARK: Results

    private let texts = "PISTAGES\0PIRECOV1\0PISTARTS\0[chip] error\0[drive] link\0"

    /// Two entries that only wait, then: mov x9, #0x41080000; mov sp, x9; b <a place of its own>
    private func loader(texts: String? = nil, name: String = "PLANCK  TXT") -> Data {
        var data = Data()
        for _ in 0..<2 { data += words(0xD503_205F, 0x17FF_FFFF, 0xD503_201F, 0xD503_201F) }
        for entry in 2..<3 { data += words(0xD2A8_2109, 0x9100_013F, 0x1400_0000 | UInt32((0x60 + 4 * entry - 16 * entry - 8) / 4), 0xD503_201F) }
        data += words(0x1400_0000 | UInt32((0x6C - 0x30) / 4), 0, 0, 0)
        // The last one gets the number from a place behind it: ldr x9, <0x58>
        data += words(0x5800_00C9, 0x9100_013F, 0x1400_0000 | UInt32((0x70 - 0x48) / 4), 0xD503_201F, 0, 0) + bytes(UInt64(0x4108_0000))
        return data + Data(count: 0x20) + Data((texts ?? self.texts).utf8) + Data("\(name)\0".utf8)
    }

    @Test func goodLoader() throws { try LoaderBuilder.check(loader: loader()) }

    @Test func loaderWithMistakes() {
        func bad(_ change: (inout Data) -> Void) { var data = loader(); change(&data); #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(loader: data) } }
        bad { $0 = Data() }
        bad { $0 = $0.prefix(0x44) }
        bad { $0 += Data(count: 0x7_0000) }
        bad { $0.write(UInt32(0xD2A8_2029), at: 0x20) }   // a small stack, 0x41010000
        bad { $0.write(UInt64(0x4101_0000), at: 0x58) }
        bad { $0.write(UInt32(0xD503_201F), at: 0x24) }
        bad { $0.write(UInt32(0xD503_201F), at: 0x30) }
        bad { $0.write(UInt32(0x17FF_FF00), at: 0x30) }   // leads to before the loader
        bad { $0.write($0.read(UInt32.self, at: 0x28) - 2, at: 0x30) }   // two entries lead to the same place
        #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(loader: loader(texts: texts.replacing("PIRECOV1", with: "PIRECOV2"))) }
    }

    @Test func settingsFileOfTheLoader() {
        #expect(LoaderBuilder.shortName("planck.txt") == "PLANCK  TXT" && LoaderBuilder.shortName("kernel") == "KERNEL     ")
        #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(loader: loader(name: "LOADER  TXT")) }
        #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(loader: loader(name: "PLANCK  TXT\0LOADER  TXT")) }
        #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(loader: loader(name: "planck.txt")) }
    }

    /// msr daifset, #15; adr x20, <its end>; the two calls
    private func head(_ size: Int = 128, table: Int = 128) -> Data {
        let distance = table - 4
        return words(0xD503_4FDF, 0x1000_0014 | UInt32(distance & 3) << 29 | UInt32(distance >> 2) << 5) + bytes(UInt64(0x4100_0040)) + bytes(UInt64(0x4100_0020)) + Data(count: size - 24)
    }

    @Test func heads() throws {
        try LoaderBuilder.check(head: head())
        for bad in [Data(), head(120, table: 120), head(table: 124), head(192), Data(count: 128), head().replacing(bytes(UInt64(0x4100_0040)), with: Data(count: 8))] {
            #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.check(head: Data(bad)) }
        }
    }

    // MARK: Files of the linkers

    /// Text of 16 bytes at the base, 8 bytes of variables 32 behind it, and 24 more that are zero and not in the file.
    private func elf(kind: UInt16 = 2, sectionKind: UInt32 = 8) -> Data {
        let base = UInt64(LoaderBuilder.base), names = Data("\0.text\0.data\0.bss\0".utf8)
        var file = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1]) + Data(count: 9)
        file += bytes(kind) + bytes(UInt16(183)) + bytes(UInt32(1)) + bytes(base) + bytes(UInt64(64)) + bytes(UInt64(256)) + bytes(UInt32(0))
        file += [64, 56, 2, 64, 5, 4].reduce(into: Data()) { $0 += bytes(UInt16($1)) }
        for (offset, address, inFile, size) in [(176, base, 16, 16), (192, base + 32, 8, 32)] as [(UInt64, UInt64, UInt64, UInt64)] {
            file += bytes(UInt32(1)) + bytes(UInt32(7)) + [offset, address, address, inFile, size, 1].reduce(into: Data()) { $0 += bytes($1) }
        }
        file += Data(repeating: 0xAA, count: 16) + Data(repeating: 0xBB, count: 8) + names
        file += Data(count: 256 - file.count) + Data(count: 64)
        for (name, type, flags, address, offset, size) in [(1, 1, 6, base, 176, 16), (7, 1, 3, base + 32, 192, 8), (13, sectionKind, 3, base + 40, 200, 24), (0, 3, 0, 0, 200, UInt64(names.count))] as [(UInt32, UInt32, UInt64, UInt64, UInt64, UInt64)] {
            file += bytes(name) + bytes(type) + [flags, address, offset, size].reduce(into: Data()) { $0 += bytes($1) } + Data(count: 4) + bytes(UInt32(1)) + Data(count: 16)
        }
        return file
    }

    private func machO(openPlaces: UInt32 = 0) -> Data {
        let base = UInt64(LoaderBuilder.base)
        func segment(_ address: UInt64, _ offset: UInt64, _ inFile: UInt64, _ sections: [(UInt64, UInt64)]) -> Data {
            var data = bytes(UInt32(0x19)) + bytes(UInt32(72 + 80 * sections.count)) + Data(count: 16) + [address, 64, offset, inFile].reduce(into: Data()) { $0 += bytes($1) }
            data += Data(count: 8) + bytes(UInt32(sections.count)) + Data(count: 4)
            for (start, size) in sections { data += Data(count: 32) + bytes(start) + bytes(size) + Data(count: 12) + bytes(openPlaces) + Data(count: 16) }
            return data
        }
        // The later address first, as Apple's linker does it. The file has more of the first one than its sections, and less of the second
        let commands = segment(base + 32, 1040, 8, [(base + 32, 8), (base + 40, 24)]) + segment(base, 1024, 24, [(base, 16)]) + bytes(UInt32(0x1B)) + bytes(UInt32(24)) + Data(count: 16)
        let header = [0xFEED_FACF, 0x0100_000C, 0, 5, 3, UInt32(commands.count), 0, 0].reduce(into: Data()) { $0 += bytes($1) }
        return header + commands + Data(count: 1024 - header.count - commands.count) + Data(repeating: 0xAA, count: 16) + Data(repeating: 0xBB, count: 8)
    }

    private var memory: Data { Data(repeating: 0xAA, count: 16) + Data(count: 16) + Data(repeating: 0xBB, count: 8) + Data(count: 24) }

    @Test func variablesThatAreZeroAreThere() throws {
        #expect(try ELFFile(elf()).flat() == memory)
        #expect(try MachOFile.flat(machO()) == memory)
    }

    @Test func openPlacesAreRefused() {
        #expect(throws: LoaderBuilder.Failure.self) { try ELFFile(elf(sectionKind: 4)).flat() }
        #expect(throws: LoaderBuilder.Failure.self) { try ELFFile(elf(kind: 1)).flat() }
        #expect(throws: LoaderBuilder.Failure.self) { try MachOFile.flat(machO(openPlaces: 1)) }
    }

    /// Only a file with one section that is loaded needs no linker.
    @Test func headIsCompleteInItself() throws {
        var file = elf(kind: 1)
        #expect(throws: LoaderBuilder.Failure.self) { try ELFFile(file).onlyText() }
        for section in [2, 3] { file.write(UInt64(0), at: 256 + 64 * section + 32) }
        #expect(try ELFFile(file).onlyText() == Data(repeating: 0xAA, count: 16))
        file.write(UInt32(4), at: 256 + 64 * 3 + 4)
        file.write(UInt64(24), at: 256 + 64 * 3 + 32)
        #expect(throws: LoaderBuilder.Failure.self) { try ELFFile(file).onlyText() }
    }

    /// Cut anywhere, or with any byte changed: an error or some result, but no crash.
    @Test func damagedFiles() {
        for whole in [elf(), machO()] {
            func open(_ data: Data) { _ = try? ELFFile(data).flat(); _ = try? ELFFile(data).onlyText(); _ = try? MachOFile.flat(data) }
            for count in 0..<whole.count { open(whole.prefix(count)) }
            for at in whole.indices { for value in [0, 1, 0x7F, 0x80, 0xFF] as [UInt8] { var data = whole; data[at] = value; open(data) } }
        }
        #expect(throws: LoaderBuilder.Failure.self) { try MachOFile.flat(machO().prefix(1030)) }
        #expect(throws: LoaderBuilder.Failure.self) { try ELFFile(elf().prefix(500)) }
    }

    // MARK: Source

    /// As in the published build.sh of three versions: the first one, the one that also starts from an SD card, and one that writes its files in another way.
    private static let scripts = [#"""
        CC=${CC:-aarch64-none-elf-gcc}; command -v "$CC" > /dev/null || { echo "no $CC: see README.md, Building"; exit 1; }
        "$CC" -Os -ffreestanding -nostdlib -mgeneral-regs-only -mstrict-align -march=armv8-a+crc -fno-pic -Wall -Wextra -Werror -I"$H" -Wl,-T,"$H/launch.ld",--build-id=none -o "$W/elf" \
            "$H"/{one,stage,nor}.c "$H/secondary.S"
        "${T}nm" "$W/elf"
        """#, #"""
        how=(-Os -ffreestanding -mgeneral-regs-only -mstrict-align -march=armv8-a+crc -fno-pic -Wall -Wextra -Werror -I"$H")
        "$CC" "${how[@]}" -std=gnu++20 -fno-exceptions -fno-rtti -fno-threadsafe-statics -c -o "$W/card.o" "$H/card.cpp"
        "$CC" "${how[@]}" -std=gnu++20 -fno-exceptions -fno-rtti -fno-threadsafe-statics -c -o "$W/monitor.o" "$H/monitor.cpp"
        "$CC" "${how[@]}" -nostdlib -Wl,-T,"$H/launch.ld",--no-warn-rwx-segments,--build-id=none -o "$W/elf" \
            "$H"/{one,stage,nor}.c "$H/secondary.S" "$W/card.o" "$W/monitor.o"
        "${T}nm" "$W/elf"
        """#, #"""
        how=(-Os -ffreestanding -mgeneral-regs-only -mstrict-align -march=armv8-a+crc -fno-pic -Wall -Wextra -Werror -I"$H")
        for f in card monitor; do "$CC" "${how[@]}" -std=gnu++20 -fno-exceptions -fno-rtti -fno-threadsafe-statics -c -o "$W/$f.o" "$H/$f.cpp"; done
        "$CC" "${how[@]}" -nostdlib -Wl,-T,"$H/launch.ld",--no-warn-rwx-segments,--build-id=none -o "$W/elf" \
            "$H"/{one,stage,nor}.c "$H"/{secondary,fault}.S "$W"/{card,monitor}.o
        "${T}nm" "$W/elf"
        """#]

    @Test func scriptSaysTheFiles() throws {
        let compiled = ["one.c", "stage.c", "nor.c", "secondary.S"], separate = ["card.cpp", "monitor.cpp"]
        try #expect(Self.scripts.map(LoaderBuilder.layout) == [.init(compiled: compiled), .init(compiled: compiled, separate: separate), .init(compiled: compiled + ["fault.S"], separate: separate)])
    }

    /// Another way to compile would make another loader than its author's, and nobody would see it.
    @Test func everyWordOfTheScriptIsKnown() {
        let changes = [("-Os", "-O2"), (" -mstrict-align", ""), ("-fno-pic", "-fno-pic -flto"), ("\"$CC\" ", "clang "), ("-nostdlib ", ""), ("-o \"$W/elf\"", ""), ("$H/secondary.S\"", "$H/secondary.S\" $MORE"), ("$H/secondary.S\"", "$H/secondary.S\" \"$H\"/*.c"),
                       ("$H/secondary.S\"", "$H/secondary.S\" libmore.a"), ("one,stage,nor}", "stage,one,nor}"), ("one,stage,nor}", "one,one}"), ("\"$H\"/{one", "\"$H\"/sub/{one"), ("  \"${T}nm", "  $X \"$CC\" -c more.c\n\"${T}nm")]
        for script in Self.scripts { for (old, new) in changes where script.contains(old) { #expect(throws: LoaderBuilder.Failure.self, "\(new)") { try LoaderBuilder.layout(of: script.replacing(old, with: new)) } } }
        for (old, new) in [(" -fno-rtti", ""), ("how=(", "how=() what=("), ("-c -o", "-c -flto -o"), (" \"$W/monitor.o\"\n", "\n"), ("\"$W/card.o\" \"$W/monitor.o\"", "\"$W/monitor.o\" \"$W/card.o\""), ("\"$H/secondary.S\" \"$W/card.o\"", "\"$W/card.o\" \"$H/secondary.S\""), ("$H/card.cpp", "$H/other.cpp"), ("$H/card.cpp", "$H/card.c")] {
            #expect(throws: LoaderBuilder.Failure.self, "\(new)") { try LoaderBuilder.layout(of: Self.scripts[1].replacing(old, with: new)) }
        }
        for (old, new) in [("for f in card monitor", "for f in card"), ("for f in card monitor", "for g in card monitor"), ("; done", " && true; done"), ("{card,monitor}.o", "{monitor,card}.o")] {
            #expect(throws: LoaderBuilder.Failure.self, "\(new)") { try LoaderBuilder.layout(of: Self.scripts[2].replacing(old, with: new)) }
        }
        #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.layout(of: "") }
    }

    /// Files that others take in are known, and one that nothing asks for stops the build, as does one that isn't there.
    @Test func everyFileHasItsUse() throws {
        let layout = try LoaderBuilder.layout(of: Self.scripts[1]), texts = ["one.c": "  # include \"fetch.c\"\n", "fetch.c": "#include \"launch.c\"\n#include \"nor.h\"\n", "head.S": "#include \"counter24.S\"\n", "nor.c": "// #include \"usb.c\"\n"]
        let files = layout.compiled + layout.separate + ["fetch.c", "launch.c", "counter24.S", "head.S", "launch.ld", "any.h", "letters/letters.h", "SDHost.hpp"]
        func check(_ files: [String]) throws { try LoaderBuilder.check(files, layout) { texts[$0] ?? "" } }
        try check(files)
        #expect(throws: LoaderBuilder.Failure.self) { try check(files + ["usb.c"]) }
        for gone in ["nor.c", "card.cpp", "launch.c", "counter24.S", "head.S", "launch.ld"] { #expect(throws: LoaderBuilder.Failure.self, "\(gone)") { try check(files.filter { $0 != gone }) } }
    }

    @Test func faultsHaveTheirPlace() {
        for good in ["", "0000000041000000 S _start\n0000000041016800 T _vectors\n0000000041016800 T vectors\n", "0000000041001001 t myvectors\n"] { #expect(throws: Never.self) { try LoaderBuilder.checkVectors(good) } }
        for bad in ["0000000041016880 T vectors\n", "0000000041016800 T _vectors\n0000000041016400 T vectors"] { #expect(throws: LoaderBuilder.Failure.self) { try LoaderBuilder.checkVectors(bad) } }
    }

    @Test func namesOfTwoKinds() {
        #expect(LoaderBuilder.bothNames(of: (["_enter", "secondary", "_other"], ["enter", "_secondary", "_other", "_nowhere"])) == ["-alias", "secondary", "_secondary", "-alias", "_enter", "enter"])
    }

    @Test func formOfTheSecondFileIsRead() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(LoaderBuilder.recoveryForm(of: folder) == nil)
        for (text, form) in [("import os\nBASE = 0x43000000\n", nil), ("import os\n\nFORM = 2      # of recovery.img\n", 2), ("# FORM = 3\n FORM = 3\n", nil), ("FORM = 12\n", 12)] as [(String, Int?)] {
            try text.write(to: folder.appending(path: "pack.py"), atomically: true, encoding: .utf8)
            #expect(LoaderBuilder.recoveryForm(of: folder) == form)
        }
    }

    // MARK: All of it, with Apple's compiler

    private func source(in folder: URL, _ script: String = scripts[0]) throws -> URL {
        let layout = try LoaderBuilder.layout(of: script)
        let source = folder.appending(path: "a source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        var files = Dictionary(uniqueKeysWithValues: layout.compiled.map { ($0, "int in_\($0.dropLast(2))(void) { return 1; }\n") })
        files["launch.ld"] = ""
        files["build.sh"] = script
        if !layout.separate.isEmpty {
            files["card.cpp"] = "#include \"card.hpp\"\nextern \"C\" int in_card(void) { return Card<int>::value; }\n"
            files["card.hpp"] = "template <typename T> struct Card { static constexpr T value = 1; };\n"
            files["monitor.cpp"] = "extern \"C\" int in_monitor(void) { return 1; }\n"
        }
        if layout.compiled.contains("fault.S") { files["fault.S"] = ".text\n.balign 2048\n.globl vectors\nvectors: b fault\n" }
        files["fetch.c"] = "#include \"launch.c\"\n"
        files["counter24.S"] = "nop\n"
        files["letters/letters.h"] = "#define LETTER 1\n"
        files["stage.c"] = "#include \"letters/letters.h\"\nextern char vectors[] __attribute__((weak)); int in_stage(void) { return LETTER; }\nvoid fault(void) { }\n"
        // Not a part of it
        files["test/one-test.c"] = "mistake"
        files["handoff.c"] = "void handoff(void) { texts[0]; counter++; }\n"
        files["launch.c"] = #"""
            __asm__(".section .text.head,\"ax\"\n .globl _start\n_start:\n0: wfe\n b 0b\n nop\n nop\n1: wfe\n b 1b\n nop\n nop\n"
                    " ldr x9, =0x41080000\n mov sp, x9\n b enter\n nop\n b secondary\n .balign 64\n ldr x9, =0x41080000\n mov sp, x9\n b handoff\n nop\n");
            const char *volatile texts[] = { "PISTAGES", "PIRECOV1", "PISTARTS", "[chip] error", "[drive] link", "PLANCK  TXT" };
            volatile int counter; static volatile char room[5000];
            #include "handoff.c"
            void enter(void) { counter = room[4999]; }
            """#
        files["one.c"] = "#include \"fetch.c\"\n"
        files["secondary.S"] = ".text\n.globl secondary\nsecondary: ret\n"
        files["head.S"] = ".text\nmsr daifset, #15\nadr x20, table\nldr x9, =0x41000040\nldr x9, =0x41000020\n#include \"counter24.S\"\n.ltorg\n.balign 64\ntable:\n"
        for folder in ["letters", "test"] { try FileManager.default.createDirectory(at: source.appending(path: folder), withIntermediateDirectories: true) }
        for (name, text) in files { try text.write(to: source.appending(path: name), atomically: true, encoding: .utf8) }
        return source
    }

    @Test(arguments: scripts) func buildsWithApplesCompiler(script: String) async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
        let source = try source(in: folder, script), work = folder.appending(path: "a work folder"), before = try String(contentsOf: source.appending(path: "launch.c"), encoding: .utf8)
        func builder(_ compiler: LoaderBuilder.Compiler) -> LoaderBuilder {
            LoaderBuilder(source: source, compiler: compiler, work: work, environment: ["PATH": "/usr/bin:/bin"], log: folder.appending(path: "log"))
        }
        let first = try await builder(.apple).build(), second = try await builder(.apple).build()
        #expect(first == second && first.head.count == 64 && first.binary.count > 5000)
        let apples = await builder(.apple).compilerVersion(), none = await builder(.gnu(folder)).compilerVersion()
        #expect(apples.contains("clang version") && none == "unknown")
        #expect(try String(contentsOf: source.appending(path: "launch.c"), encoding: .utf8) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)

        await #expect(throws: LoaderBuilder.Failure.self) { _ = try await builder(.gnu(folder)).build() }
        try "mistake".write(to: source.appending(path: "nor.c"), atomically: true, encoding: .utf8)
        await #expect(throws: LoaderBuilder.Failure.self) { _ = try await builder(.apple).build() }
        try "".write(to: source.appending(path: "usb.c"), atomically: true, encoding: .utf8)
        await #expect(throws: LoaderBuilder.Failure.self) { _ = try await builder(.apple).build() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
    }

    @Test func cancelLeavesNothing() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
        let source = try source(in: folder), work = folder.appending(path: "work")
        let task = Task { try await LoaderBuilder(source: source, compiler: .apple, work: work, environment: ["PATH": "/usr/bin:/bin"], log: folder.appending(path: "log")).build() }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).isEmpty)
    }
}

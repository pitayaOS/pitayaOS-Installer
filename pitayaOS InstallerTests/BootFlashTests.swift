import Foundation
import Testing
@testable import pitayaOS_Installer

/// A made-up boot chip in the form of Raspberry Pi's images: nothing of theirs is in the tests.
struct BootFlashTests {
    private static func image(_ settings: [String], signature: Data? = nil, size: Int = BootFlash.size) -> Data {
        func number(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        var data = Data()
        func add(_ magic: UInt32, _ body: Data) { data += number(magic) + number(UInt32(body.count)) + body; data += Data(repeating: 0xFF, count: (8 - data.count % 8) % 8) }
        func file(_ name: String, _ body: Data) -> Data { Data(name.utf8) + Data(count: 12 - name.utf8.count) + Data(count: 4) + body }
        add(0x55AAF00F, Data(repeating: 7, count: 5000))
        for text in settings { add(0x55AAF11F, file("bootconf.txt", Data(text.utf8))) }
        if let signature { add(0x55AAF11F, file("bootconf.sig", signature)) }
        add(0x55AAFEEF, Data(repeating: 0xFF, count: 3000))
        return data + Data(repeating: 0xFF, count: size - data.count)
    }
    private static let usual = "[all]\nBOOT_UART=1\nBOOT_ORDER=0xf461\nPOWER_OFF_ON_HALT=0\n"

    @Test func onlyTheDigitsChange() throws {
        let flash = try BootFlash(Self.image([Self.usual])), changed = try flash.with(.ssdFirst)
        #expect(flash.order == .cardFirst && flash.text == Self.usual && changed.order == .ssdFirst && changed.text == Self.usual.replacingOccurrences(of: "f461", with: "f416"))
        #expect(zip(flash.data, changed.data).count { $0 != $1 } == 2 && changed.data.count == flash.data.count)
        #expect(try changed.with(.cardFirst) == flash, "and back again")
    }

    @Test func whatItDoesNotKnowStaysAsItIs() {
        func refuses(_ data: Data) -> Bool { (try? BootFlash(data)) == nil }
        #expect(refuses(Data()) && refuses(Self.image([Self.usual], size: 512 << 10)) && refuses(Data(repeating: 0xFF, count: BootFlash.size)) && refuses(Data(count: BootFlash.size)))
        // None, two of them, one only at times, and one with more behind it
        #expect(refuses(Self.image([])) && refuses(Self.image([Self.usual, Self.usual])) && refuses(Self.image(["[all]\nBOOT_UART=1\n"])))
        #expect(refuses(Self.image([Self.usual + "[gpio4=1]\nBOOT_ORDER=0xf41\n"])) && refuses(Self.image(["BOOT_ORDER=0xf461 # mine\n"])) && refuses(Self.image(["#BOOT_ORDER=0xf461\n"])))
        #expect(refuses(Self.image([Self.usual + "SIGNED_BOOT=1\n"])) && !refuses(Self.image([Self.usual + "SIGNED_BOOT=0\n"])))
        #expect(refuses(Self.image([Self.usual], signature: Data([1, 2, 3]))) && !refuses(Self.image([Self.usual], signature: Data(count: 64))))
        var broken = Self.image([Self.usual])
        broken[4] = 0x7F
        #expect(refuses(broken))
    }

    @Test func anOlderOneHasNoRoom() throws {
        let flash = try BootFlash(Self.image(["BOOT_ORDER=0xf41\n"]))
        #expect(flash.order.title == "SD card, USB")
        #expect(throws: BootFlash.Failure.self) { _ = try flash.with(.ssdFirst) }
    }

    @Test func ordersInWords() {
        #expect(BootOrder.offered.map(\.title) == ["SSD, SD card, USB", "SD card, SSD, USB", "USB, SSD, SD card"] && BootOrder(digits: "F2461").title == "SD card, SSD, USB, Network")
    }
}

import Foundation

/// The chip with a Raspberry Pi's own bootloader and its settings, as it was read: 2 MB in sections, each with a mark and its length before it.
/// The form is that of rpi-eeprom-config (github.com/raspberrypi/rpi-eeprom). Only the order of the drives is ever changed here, byte for byte in its place.
nonisolated struct BootFlash: Equatable, Sendable {
    struct Failure: LocalizedError, Equatable { let errorDescription: String? }

    static let size = 2 << 20
    private static let settingsName = "bootconf.txt", file: UInt32 = 0x55AA_F11F, mark: UInt32 = 0x55AA_F00F, mask: UInt32 = 0xFFFF_F00F
    /// The bootloader keeps its own notes in the last 4 KB.
    private static let end = size - 4096

    let data: Data
    /// Where the text of the settings lies.
    let settings: Range<Int>
    /// Where the digits behind BOOT_ORDER=0x lie.
    private let digits: Range<Int>

    init(_ data: Data) throws {
        let data = Data(data)
        guard data.count == Self.size else { throw Failure(errorDescription: "The Raspberry Pi’s boot chip has another size than this app knows.") }
        let unknown = Failure(errorDescription: "The bootloader of this Raspberry Pi has a form that this app doesn’t know.")
        func number(_ at: Int) -> UInt32 { data[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        var at = 0, places: [Range<Int>] = [], count = 0
        while at + 8 <= Self.end {
            let magic = number(at), length = Int(number(at + 4))
            // Empty from here on
            if magic == 0 || magic == .max { break }
            guard magic & Self.mask == Self.mark, length <= Self.end - at - 8 else { throw unknown }
            if magic == Self.file, length >= 16 {
                let name = String(decoding: data[at + 8..<at + 20].prefix { $0 != 0 }, as: UTF8.self)
                if name == Self.settingsName { places.append(at + 24..<at + 8 + length) }
                // Whoever signs the settings doesn't want them changed
                if name == "bootconf.sig", data[at + 24..<at + 8 + length].contains(where: { $0 != 0 && $0 != 0xFF }) { throw Failure(errorDescription: "The settings of this Raspberry Pi are signed. This app leaves them as they are.") }
            }
            count += 1
            at = (at + 8 + length + 7) & ~7
        }
        guard count > 1, places.count == 1, let settings = places.first else { throw unknown }
        let text = String(decoding: data[settings], as: UTF8.self)
        guard text.utf8.count == settings.count, !text.contains(/(?m)^\s*SIGNED_BOOT\s*=\s*[^0\s]/) else { throw Failure(errorDescription: "The settings of this Raspberry Pi are locked. This app leaves them as they are.") }
        // One line, and nothing that makes it count only at times
        let lines = text.matches(of: /(?m)^BOOT_ORDER=0x([0-9a-fA-F]{1,8})[ \t\r]*$/)
        guard lines.count == 1, let line = lines.first, text.matches(of: /BOOT_ORDER/).count == 1 else { throw Failure(errorDescription: "The order of this Raspberry Pi is set in a way that this app doesn’t change.") }
        let start = settings.lowerBound + text[..<line.output.1.startIndex].utf8.count
        (self.data, self.settings, digits) = (data, settings, start..<start + line.output.1.utf8.count)
    }

    var text: String { String(decoding: data[settings], as: UTF8.self) }
    var order: BootOrder { BootOrder(digits: String(decoding: data[digits], as: UTF8.self)) }

    /// The same in every other byte. The settings lie in a part of their own, so nothing has to move if the new order isn't longer.
    func with(_ order: BootOrder) throws -> BootFlash {
        guard order.digits.utf8.count <= digits.count else { throw Failure(errorDescription: "The new order needs more room than the old one has.") }
        var changed = data
        changed.replaceSubrange(digits, with: Data(order.digits.utf8) + Data(repeating: 0x20, count: digits.count - order.digits.utf8.count))
        let flash = try BootFlash(changed)
        guard flash.order == order else { throw Failure(errorDescription: "The new order couldn’t be set.") }
        return flash
    }
}

/// In which order a Raspberry Pi looks for something to start. It is written as digits that are read from the right.
nonisolated struct BootOrder: Hashable, Sendable {
    let digits: String
    init(digits: String) { self.digits = digits.lowercased() }

    static let ssdFirst = BootOrder(digits: "f416"), cardFirst = BootOrder(digits: "f461"), usbFirst = BootOrder(digits: "f164")
    /// Those that the app offers. The second one is Raspberry Pi's own.
    static let offered = [ssdFirst, cardFirst, usbFirst]

    /// "SSD, SD card, USB"
    var title: String {
        digits.reversed().compactMap { digit -> String? in
            switch digit {
            case "1": "SD card"
            case "2": "Network"
            case "3": "USB-C cable"
            case "4", "5": "USB"
            case "6": "SSD"
            case "7": "Internet"
            // Stop, and again from the beginning
            case "e", "f", "0": nil
            default: "Something else (\(digit))"
            }
        }.joined(separator: ", ")
    }
}

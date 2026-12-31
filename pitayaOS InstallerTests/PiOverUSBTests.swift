import Foundation
import Synchronization
import Testing
@testable import pitayaOS_Installer

/// A Raspberry Pi 5 that is played: its ROM, the first program, and its small Linux.
nonisolated final class PlayedPi: PiPorts, Sendable {
    struct Behavior: Sendable {
        /// How often it falls back to its beginning after it got everything.
        var falls = 0
        /// How often the cable goes in the middle of the system.
        var cuts = 0
        /// Whether it is gone for good after the first program.
        var dies = false
        var refuses = false
        /// It says that it is busy so many times before each answer.
        var silent = 0
        var asks = ["*SERIAL_NUMBER*10000000abcdef01*", "mcb.bin", "missing.bin", "config.txt", "boot.sig", "boot.img"]
    }

    private struct Board { var state = PiDevice.State.waiting, id: UInt64 = 1, falls = 0, cuts = 0, received: [String: Data] = [:], gone = false }
    private let board = Mutex(Board())
    let behavior: Behavior, others: [PiDevice]
    init(_ behavior: Behavior = Behavior(), others: [PiDevice] = []) { (self.behavior, self.others) = (behavior, others) }

    var received: [String: Data] { board.withLock { $0.received } }
    var starts: Int { board.withLock { $0.falls + $0.cuts } }

    func devices() -> [PiDevice] { others + board.withLock { $0.gone ? [] : [PiDevice(id: $0.id, place: 7, state: $0.state, chip: "BCM2712D0")] } }

    func open(_ device: PiDevice) async throws -> any PiLink {
        if behavior.refuses { throw PiLinkProblem.refused("Not permitted.") }
        guard device.place == 7, board.withLock({ $0.id == device.id }) else { throw PiLinkProblem.gone }
        return Link(self, device)
    }

    private func become(_ state: PiDevice.State) { board.withLock { $0.id += 1; $0.state = state } }

    private final class Link: PiLink {
        private struct Talk { var announced = -1, got = Data(), at = 0, step = 0, name = "", silent = 0, sizes: [Int] = [] }
        private let pi: PlayedPi, device: PiDevice, talk = Mutex(Talk())
        init(_ pi: PlayedPi, _ device: PiDevice) { (self.pi, self.device) = (pi, device) }

        private func check() throws(PiLinkProblem) { if pi.board.withLock({ $0.id != device.id || $0.gone }) { throw .gone } }

        func announce(_ bytes: Int) throws(PiLinkProblem) {
            try check()
            // The size of a file stands here, and nothing follows; before its contents it is said once more
            talk.withLock { $0.announced = bytes; $0.got = Data() }
        }

        func send(_ data: Data) throws(PiLinkProblem) {
            try check()
            let (whole, name, count) = talk.withLock { talk in talk.got += data; return (talk.got.count == talk.announced ? talk.got : nil, talk.name, talk.got.count) }
            if name == "boot.img", count > 20_000, pi.board.withLock({ board in if board.cuts < pi.behavior.cuts { board.cuts += 1; return true } else { return false } }) { pi.become(.waiting); throw .gone }
            guard let whole else { return }
            if device.state == .waiting {
                if whole.count == 24 { pi.board.withLock { $0.received["message"] = whole } } else { pi.board.withLock { $0.received["bootcode5.bin"] = whole } }
            } else { pi.board.withLock { $0.received[name] = whole } }
        }

        func ask(_ bytes: Int) throws(PiLinkProblem) -> Data {
            try check()
            if device.state == .waiting {
                if pi.behavior.dies { pi.board.withLock { $0.gone = true }; throw .gone }
                pi.become(.asking)
                return Data(count: 4)
            }
            if talk.withLock({ talk in talk.silent += 1; if talk.silent <= pi.behavior.silent { return true }; talk.silent = 0; return false }) { throw .silent }
            let question: (Int, String)? = talk.withLock { talk in
                // Size, contents, next one
                guard talk.at < pi.behavior.asks.count else { return nil }
                let name = pi.behavior.asks[talk.at], step = talk.step
                // Whoever has nothing to give is not asked for it
                if step == 1, talk.announced == 0 || name.hasPrefix("*") { (talk.at, talk.step) = (talk.at + 1, 0); guard talk.at < pi.behavior.asks.count else { return nil }; talk.name = pi.behavior.asks[talk.at]; talk.step = 1; return (0, talk.name) }
                talk.name = name
                if step == 0 { talk.step = 1 } else { (talk.at, talk.step) = (talk.at + 1, 0) }
                return (step, name)
            }
            guard let question else {
                let falls = pi.board.withLock { board in if board.falls < pi.behavior.falls { board.falls += 1; return true } else { return false } }
                // The answer still comes, and then it goes
                Task { [pi] in try? await Task.sleep(for: .milliseconds(5)); pi.become(falls ? .waiting : .offering) }
                return Self.message(2, "")
            }
            return Self.message(question.0, question.1)
        }

        static func message(_ command: UInt8, _ name: String) -> Data { Data([command, 0, 0, 0]) + Data(name.utf8) + Data(count: 256 - name.utf8.count) }
        static func message(_ command: Int, _ name: String) -> Data { message(UInt8(command), name) }
    }
}

@MainActor struct PiOverUSBTests {
    nonisolated private static func tar(_ files: [(String, Data)]) -> Data {
        files.reduce(into: Data()) { tar, file in
            var header = Data(count: 512)
            header.replaceSubrange(0..<file.0.utf8.count, with: Data(file.0.utf8))
            header.replaceSubrange(124..<135, with: Data(String(format: "%011o", file.1.count).utf8))
            tar += header + file.1 + Data(count: (512 - file.1.count % 512) % 512)
        } + Data(count: 1024)
    }

    nonisolated private static let program = Data((0..<69_494).map { UInt8(truncatingIfNeeded: $0 &* 7) }), system = Data((0..<100_001).map { UInt8(truncatingIfNeeded: $0 &* 13) })
    nonisolated private static func starter() throws -> PiStarter {
        try PiStarter(downloads: ["firmware/bootfiles.bin": tar([("2711/", Data()), ("2711/bootcode4.bin", Data([1])), ("2712/", Data()), ("2712/bootcode5.bin", program), ("2712/mcb.bin", Data([5, 6]))]),
                                  "mass-storage-gadget64/config.txt": Data("boot_ramdisk=1\n".utf8), "mass-storage-gadget64/boot.img": system])
    }

    private static let quick = PiConnection.Times(step: .milliseconds(2), pause: .milliseconds(1), back: 0.5, offer: 0.5)

    private static func run(_ pi: PlayedPi, starter: @escaping @Sendable () async throws -> PiStarter = { try PiOverUSBTests.starter() }) async -> (PiConnection, [PiConnection.State]) {
        let connection = PiConnection(ports: pi, times: quick, starter: starter)
        connection.look()
        var states = [connection.state]
        connection.start()
        while connection.isBusy {
            if connection.state != states.last { states.append(connection.state) }
            await Task.yield()
        }
        return (connection, states + [connection.state])
    }

    @Test func itComesUpWithWhatItAskedFor() async throws {
        let pi = PlayedPi(), (connection, states) = await Self.run(pi)
        #expect(states.first == .ready(chip: "BCM2712D0") && states.last == .offering && connection.state == .offering)
        #expect(pi.received["message"] == Data([0x76, 0x0F, 0x01, 0x00]) + Data(count: 20), "69,494 bytes, the lowest byte first")
        #expect(pi.received["bootcode5.bin"] == Self.program && pi.received["boot.img"] == Self.system && pi.received["mcb.bin"] == Data([5, 6]) && pi.received["config.txt"] == Data("boot_ramdisk=1\n".utf8))
        #expect(pi.received["missing.bin"] == nil && pi.received["boot.sig"] == nil)
    }

    /// Everything was sent, and it stood at the beginning again.
    @Test func itIsSentAgainThreeTimesAtMost() async {
        for falls in 0..<PiConnection.tries {
            let pi = PlayedPi(.init(falls: falls)), (connection, _) = await Self.run(pi)
            #expect(connection.state == .offering && pi.starts == falls)
        }
        let pi = PlayedPi(.init(falls: 10)), (connection, _) = await Self.run(pi)
        guard case .trouble(let text) = connection.state else { Issue.record("\(connection.state)"); return }
        #expect(text.contains("didn’t appear") && pi.starts == PiConnection.tries && connection.canStart)
        // And once more by hand
        connection.start()
        #expect(connection.state == .downloading)
        connection.stop()
        while connection.isBusy { await Task.yield() }
        // Stopped in the middle, it may wait for the rest of a file: only the button helps then
        #expect(connection.state == .ready(chip: "BCM2712D0") || { if case .trouble(let text) = connection.state { text.contains("canceled") } else { false } }())
    }

    @Test func aCableThatGoesIsNoticed() async {
        let cut = PlayedPi(.init(cuts: 1)), (back, _) = await Self.run(cut)
        #expect(back.state == .offering && cut.starts == 1)
        let dead = PlayedPi(.init(dies: true)), (gone, _) = await Self.run(dead)
        #expect(gone.state == .trouble("The Raspberry Pi was disconnected. Check the cable, then start again with the power button.") && !gone.canStart)
        let refused = PlayedPi(.init(refuses: true)), (closed, _) = await Self.run(refused)
        guard case .trouble(let text) = closed.state else { Issue.record("\(closed.state)"); return }
        #expect(text.contains("can’t communicate") && text.contains("Not permitted."))
    }

    /// Too little power, or a loose cable: it comes back to its beginning each time. That has to end, with a word on what to do.
    @Test func itDoesNotStartAgainForEver() async {
        let pi = PlayedPi(.init(cuts: 1000)), (connection, _) = await Self.run(pi)
        guard case .trouble(let text) = connection.state else { Issue.record("\(connection.state)"); return }
        #expect(text.contains("keeps restarting") && pi.starts == PiConnection.tries)
    }

    /// One that has stopped listening, for example after Cancel in the middle of a file.
    @Test func aSilentBoardIsNotAskedForEver() async throws {
        let link = SilentLink(), start = ContinuousClock.now
        #expect(try await Self.starter().serve(over: link, patience: .milliseconds(50), pause: .milliseconds(5)) == false)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    nonisolated private struct SilentLink: PiLink {
        func announce(_ bytes: Int) throws(PiLinkProblem) { throw .silent }
        func send(_ data: Data) throws(PiLinkProblem) { throw .silent }
        func ask(_ bytes: Int) throws(PiLinkProblem) -> Data { throw .silent }
    }

    @Test func aSlowBoardIsAskedAgain() async {
        let (connection, _) = await Self.run(PlayedPi(.init(silent: 3)))
        #expect(connection.state == .offering)
    }

    @Test func withoutTheFilesNothingIsSent() async {
        let pi = PlayedPi(), (connection, _) = await Self.run(pi) { throw PiStarter.Failure(errorDescription: "No network.") }
        #expect(connection.state == .trouble("No network.") && pi.received.isEmpty && connection.canStart)
    }

    @Test func onlyOneBoardAndTheRightOne() async {
        let other = PiDevice(id: 99, place: 8, state: .waiting, chip: "BCM2712C1"), old = PiDevice(id: 98, place: 9, state: .other, chip: "BCM2711")
        let two = PiConnection(ports: PlayedPi(others: [other]), times: Self.quick) { try PiOverUSBTests.starter() }
        two.look()
        two.start()
        guard case .trouble(let text) = two.state else { Issue.record("\(two.state)"); return }
        #expect(text.contains("More than one") && !two.canStart && !two.isBusy)
        #expect(PiConnection.state([old], failure: nil) == .trouble("This isn’t a Raspberry Pi 5. pitayaOS works only with Raspberry Pi 5."))
        #expect(PiConnection.state([old, other], failure: nil) == .ready(chip: "BCM2712C1") && PiConnection.state([], failure: nil) == .none)
        // Started by somebody else's program, or by the app before
        #expect(PiConnection.state([PiDevice(id: 1, place: 1, state: .offering, chip: "")], failure: "x") == .offering)
    }

    @Test func theStatesAreToldApart() {
        #expect(PiDevice.state(product: 0x2712, serialIndex: 0) == .waiting && PiDevice.state(product: 0x2712, serialIndex: 3) == .waiting && PiDevice.state(product: 0x2712, serialIndex: 1) == .asking)
        #expect(PiDevice.state(product: 0x0104, serialIndex: 3) == .offering && PiDevice.state(product: 0x2711, serialIndex: 3) == .other && PiDevice.state(product: 0x1234, serialIndex: 0) == nil)
    }

    @Test func aDamagedStarterIsRefused() throws {
        #expect(throws: PiStarter.Failure.self) { _ = try PiStarter(downloads: [:]) }
        #expect(throws: PiStarter.Failure.self) { _ = try PiStarter(downloads: ["firmware/bootfiles.bin": Self.tar([("2712/bootcode5.bin", Data([1]))])]) }
        var broken = Self.tar([("2712/bootcode5.bin", Data([1]))])
        broken.replaceSubrange(124..<135, with: Data("77777777777".utf8))
        #expect(throws: PiStarter.Failure.self) { _ = try PiStarter.archive(broken, below: "2712/") }
        #expect(try PiStarter.archive(Self.tar([("2711/a", Data([1])), ("2712/a", Data([2]))]), below: "2712/") == ["a": Data([2])])
        // Each from the one commit, by its sum
        #expect(PiStarter.source.from.contains("/raspberrypi/usbboot/\(PiStarter.commit)/") && PiStarter.source.files.allSatisfy { $0.sha256.count == 64 } && PiStarter.source.files.count == 3)
    }

    @Test func everyStateHasItsWords() {
        for state in [PiConnection.State.none, .ready(chip: ""), .ready(chip: "BCM2712D0"), .downloading, .sending(0.5), .starting, .offering, .trouble("x")] { #expect(!PiSheet.text(state).isEmpty && PiSheet.line(state).count < 24) }
    }
}

import Foundation
import IOKit
import Observation

/// A Raspberry Pi 5 on this Mac's USB-C port, from the button to its drives.
@Observable
final class PiConnection {
    enum State: Equatable {
        case none
        /// It waits, with the name of its chip.
        case ready(chip: String)
        case downloading, sending(Double), starting
        /// Its drives are on this Mac, or come in a moment.
        case offering
        case trouble(String)
    }

    private(set) var state = State.none
    /// What the last try ended with. It stays until something changes on the port.
    @ObservationIgnored private var failure: String?
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private let ports: any PiPorts
    @ObservationIgnored private let starter: @Sendable () async throws -> PiStarter
    @ObservationIgnored private let times: Times
    @ObservationIgnored private var notices: IONotificationPortRef?
    private var seen: Set<PiDevice> = []

    /// How long is waited for what. Shorter only in tests.
    struct Times: Sendable {
        var step = Duration.milliseconds(200), pause = Duration.seconds(1)
        /// For the board to come back after the first program, and for its Linux to offer the drives.
        var back = 20.0, offer = 60.0
    }

    static let tries = 3

    init(ports: any PiPorts = USBPorts(), times: Times = Times(), starter: @escaping @Sendable () async throws -> PiStarter = { try await PiStarter.downloaded() }) {
        (self.ports, self.times, self.starter) = (ports, times, starter)
    }

    var isBusy: Bool { switch state { case .downloading, .sending, .starting: true; case .none, .ready, .offering, .trouble: false } }

    /// Whether there is a board to start. After a fault, too, as long as it is still there.
    var canStart: Bool {
        guard !isBusy, state != .offering, seen.count(where: { $0.state == .waiting || $0.state == .asking }) == 1 else { return false }
        return true
    }

    /// Two boards with the same drives: nobody could tell which one is erased.
    var hasSeveral: Bool { seen.count { $0.state == .offering } > 1 }

    // MARK: Looking

    /// From now on it follows what comes and goes. It has to live as long as the app: IOKit keeps a plain pointer to it.
    func watch() {
        guard notices == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return look() }
        notices = port
        IONotificationPortSetDispatchQueue(port, .main)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let callback: IOServiceMatchingCallback = { context, iterator in
                PiConnection.empty(iterator)
                guard let context else { return }
                let connection = Unmanaged<PiConnection>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { connection.look() }
            }
            // A notice comes only after the last ones were taken out
            if IOServiceAddMatchingNotification(port, kind, USBPorts.matching, callback, me, &iterator) == KERN_SUCCESS { Self.empty(iterator) }
        }
        look()
    }

    private nonisolated static func empty(_ iterator: io_iterator_t) { while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) } }

    func look() {
        let devices = Set(ports.devices())
        if devices != seen { failure = nil }
        seen = devices
        guard run == nil else { return }
        state = Self.state(devices, failure: failure)
    }

    static func state(_ devices: Set<PiDevice>, failure: String?) -> State {
        let waiting = devices.filter { $0.state == .waiting || $0.state == .asking }
        if devices.count(where: { $0.state == .offering }) > 1 { return .trouble("More than one Raspberry Pi is connected. Connect only the one you want to install macOS on.") }
        if devices.contains(where: { $0.state == .offering }) { return .offering }
        if waiting.count > 1 { return .trouble("More than one Raspberry Pi is connected. Connect only the one you want to install macOS on.") }
        if let failure { return .trouble(failure) }
        if let device = waiting.first { return .ready(chip: device.chip) }
        if devices.contains(where: { $0.state == .other }) { return .trouble("This isn’t a Raspberry Pi 5. pitayaOS works only with Raspberry Pi 5.") }
        return .none
    }

    // MARK: Starting

    func start() {
        guard run == nil, canStart, let device = seen.first(where: { $0.state == .waiting || $0.state == .asking }) else { return }
        (failure, state) = (nil, .downloading)
        run = Task {
            var problem: String?
            do { try await bring(device.place) } catch is CancellationError {
                // In the middle of a file the board waits for the rest of it, and hears nothing else
                if case .sending = state { problem = "The connection was canceled. Unplug the Raspberry Pi, then start again with the power button." }
            } catch { problem = error.localizedDescription }
            run = nil
            seen = Set(ports.devices())
            failure = problem
            state = Self.state(seen, failure: problem)
        }
    }

    func stop() { run?.cancel() }

    private struct Failure: LocalizedError { let errorDescription: String? }
    private static let disconnected = Failure(errorDescription: "The Raspberry Pi was disconnected. Check the cable, then start again with the power button.")

    /// Until its drives are offered. If it falls back to its beginning, which a loose cable or a button held for too long can do, all of it is sent again.
    private func bring(_ place: Int) async throws {
        let starter = try await starter(), ports = ports, pause = times.pause
        var sent = false
        for _ in 0..<Self.tries {
            state = .sending(0)
            sent = false
            // The ROM, and then the program that it got. Whoever is at the ROM a second time has fallen back, and that is a new try
            var hasProgram = false
            while !sent {
                guard let device = try await wait(times.back, for: { $0.place == place && [.waiting, .asking].contains($0.state) }) else { throw Self.disconnected }
                if device.state == .waiting {
                    if hasProgram { break }
                    hasProgram = true
                }
                sent = try await Self.talk(to: device, ports, starter, pause) { share in Task { @MainActor in if case .sending = self.state { self.state = .sending(share) } } }
                // A connection that has said nothing for so long won't begin to: only the button helps
                if !sent, try await wait(times.back, for: { $0.place == place && $0.id != device.id }) == nil {
                    guard ports.devices().contains(where: { $0.place == place }) else { throw Self.disconnected }
                    throw Failure(errorDescription: "The Raspberry Pi isn’t responding. Unplug it, then start again with the power button. If that doesn’t help, try another cable or port.")
                }
            }
            guard sent else { continue }
            state = .starting
            let last = Set(ports.devices().filter { $0.place == place }.map(\.id))
            guard let next = try await wait(times.offer, for: { $0.place == place && !last.contains($0.id) || $0.place == place && $0.state == .offering }) else { continue }
            if next.state == .offering { return }
        }
        throw Failure(errorDescription: sent ? "The Raspberry Pi started, but its drives didn’t appear. Try another cable or port, and release the button as soon as the Raspberry Pi appears here." : "The Raspberry Pi keeps restarting. Try another cable or port, then start again with the power button.")
    }

    /// Nothing here may hold up the window: the board answers when it likes.
    @concurrent private static func talk(to device: PiDevice, _ ports: any PiPorts, _ starter: PiStarter, _ pause: Duration, progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        do {
            let link = try await ports.open(device)
            if device.state == .waiting { try await starter.sendSecondStage(over: link, pause: pause); return false }
            return try await starter.serve(over: link, pause: pause, progress: progress)
        } catch PiLinkProblem.refused(let why) {
            throw Failure(errorDescription: "This app can’t communicate with the Raspberry Pi. \(why)")
        } catch is PiLinkProblem { return false }
    }

    /// The first device that fits, or nil when the time is over.
    private func wait(_ seconds: Double, for fits: (PiDevice) -> Bool) async throws -> PiDevice? {
        let end = ContinuousClock.now + .seconds(seconds)
        while true {
            try Task.checkCancellation()
            if let device = ports.devices().first(where: fits) { return device }
            guard ContinuousClock.now < end else { return nil }
            try await Task.sleep(for: times.step)
        }
    }
}

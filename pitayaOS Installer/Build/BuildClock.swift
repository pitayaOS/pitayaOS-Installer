import Foundation
import Synchronization

/// How far a build is, and how long it will still take. The bar stands for time: a stage that takes ten minutes gets ten times the room of one that takes a minute.
/// What a stage will take is known from the last time on this Mac, or else from ours. While a drive is written, the bytes say it.
nonisolated struct BuildClock: Sendable {
    struct Stage: Hashable, Sendable {
        /// In seconds.
        let expected: Double
        /// Whether that was measured on this Mac. If not, this Mac may be slower or faster than ours.
        var isMeasured = false
        /// Whether the drive and its cable decide, and not the Mac.
        var isTransfer = false
    }

    private struct Report { let time, share: Double }

    /// The speed counts over so many seconds: long enough for a short pause, short enough for a drive that gets slower.
    private static let window = 30.0
    private let stages: [Stage]
    private var index = 0, began: Double, reports: [Report] = []
    /// Of the stages that are over: what they took, and what they should have taken.
    private var took = 0.0, shouldHave = 0.0
    private var shownShare = 0.0, shownAt: Double, shownRest: (seconds: Double, time: Double)?

    /// `now` is any clock's seconds. The same one has to be used everywhere.
    init(_ stages: [Stage], at now: Double) { (self.stages, shownAt, began) = (stages, now, now) }

    mutating func begin(_ index: Int, at now: Double) {
        guard index > self.index, index < stages.count else { return }
        let last = stages[self.index]
        if !last.isMeasured, !last.isTransfer { (took, shouldHave) = (took + now - began, shouldHave + last.expected) }
        (self.index, began, reports) = (index, now, [])
    }

    /// `share`: how much of this stage is done, from 0 to 1.
    mutating func report(_ share: Double, at now: Double) {
        reports.append(Report(time: now, share: min(max(share, 0), 1)))
        // One that is a little older than the window stays, so that there is always a whole one
        while reports.count > 2, reports[1].time < now - Self.window { reports.removeFirst() }
    }

    /// Never back: a bar that does that is not believed any more. The time grows only if it has become clearly longer.
    mutating func progress(at now: Double) -> (share: Double, rest: Double) {
        let rest = restOfStage(at: now) + stages.dropFirst(index + 1).map(expected).reduce(0, +), passed = max(now - shownAt, 0)
        // What is left of the bar is for the time that is left. So it moves on also when it was too far ahead, only more slowly
        if passed + rest > 0 { shownShare = min(shownShare + (1 - shownShare) * passed / (passed + rest), 0.995) }
        shownAt = now
        if let last = shownRest {
            let counted = max(last.seconds - (now - last.time), 0)
            // A little longer than thought: it stands still for a while in place of jumping
            shownRest = (rest > counted && rest < last.seconds + max(60, last.seconds * 0.2) ? min(rest, last.seconds) : rest, now)
        } else { shownRest = (rest, now) }
        return (shownShare, shownRest!.seconds)
    }

    // MARK: The parts

    /// Compared with ours, as far as this build has shown it.
    private var pace: Double { shouldHave < 10 ? 1 : min(max(took / shouldHave, 0.4), 8) }

    private func expected(_ stage: Stage) -> Double { stage.isMeasured || stage.isTransfer ? stage.expected : stage.expected * pace }

    private func restOfStage(at now: Double) -> Double {
        guard stages.indices.contains(index) else { return 0 }
        let whole = expected(stages[index]), passed = now - began
        if let first = reports.first, let last = reports.last {
            // Up to now, not up to the last report: a drive that has stopped answering is getting slower
            let time = now - first.time, gained = last.share - first.share
            return time >= 5 && gained > 0 ? (1 - last.share) * time / gained : whole * (1 - last.share)
        }
        // Nobody knows more than the time. If it takes longer than thought, the rest gets smaller and smaller, but there is always some
        let sure = whole * 0.8
        return passed < sure ? whole - passed : whole * 0.2 * exp(-(passed - sure) / max(whole * 0.6, 0.1))
    }
}

/// What each stage took the last time.
nonisolated struct BuildTimes: Sendable {
    struct Entry: Codable, Hashable, Sendable {
        let seconds: Double
        /// Another version is built from its beginning, and takes longer than the same one once more.
        let version: String
    }

    /// Measured on a Mac with M4 Max, each from its beginning, with its downloads.
    static let ours: [String: Double] = [
        "xnu": 65, "BroadcomBCM2712": 14, "RP1": 5, "BroadcomV3D71": 313, "InfineonCYW43455": 7, "PitayaMemoryDisk": 3, "PitayaSecrets": 1, "PitayaNOR": 1, "NoSealedRegisters": 1, "PitayaSMC": 3, "PitayaSetup": 3, "planckBoot": 0.1,
        "adtc": 9, "DeviceTrees": 1, "PiUtilities": 21, "kernel collection": 18, "Recovery": 45, "Setup files": 4, "Start file": 2, "Drive image": 77,
        // 27.3 GB in each direction: 39 MB/s over a Raspberry Pi's USB 2.0, and an adapter of the slower kind
        "Writing over USB-C": 700, "Verifying over USB-C": 700, "Verifying in the Raspberry Pi": 75, "Writing in an adapter": 140, "Verifying in an adapter": 140,
    ]
    /// The names of the two stages with the drive. The cable decides how long they take.
    static func writing(inBoard: Bool) -> String { "Writing \(inBoard ? "over USB-C" : "in an adapter")" }
    static func verifying(inBoard: Bool) -> String { "Verifying \(inBoard ? "over USB-C" : "in an adapter")" }
    /// The board reads its drive itself, far faster than the cable carries.
    static let verifyingInBoard = "Verifying in the Raspberry Pi"

    private let file: URL
    private(set) var entries: [String: Entry]

    init(_ file: URL) {
        self.file = file
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    func stage(_ name: String, version: String = "") -> BuildClock.Stage {
        let isTransfer = name == Self.verifyingInBoard || [true, false].contains { [Self.writing(inBoard: $0), Self.verifying(inBoard: $0)].contains(name) }
        if let last = entries[name], last.version == version { return .init(expected: max(last.seconds, 0.1), isMeasured: true, isTransfer: isTransfer) }
        return .init(expected: Self.ours[name] ?? 10, isTransfer: isTransfer)
    }

    mutating func set(_ seconds: Double, for name: String, version: String = "") {
        entries[name] = Entry(seconds: seconds, version: version)
        try? JSONEncoder().encode(entries).write(to: file)
    }
}

/// Tells the app every second how far the build is, also while a compiler says nothing for minutes.
nonisolated final class BuildReporter: Sendable {
    struct Stage: Sendable {
        /// As it is kept in the times.
        let name: String
        /// What the user reads.
        let text: String
        var version = ""
        var isVerifying = false
    }

    private struct State {
        var clock: BuildClock, times: BuildTimes
        var index = 0, began = 0.0, text = "", hasTouchedDrive = false, wasNotVerified = false, sent = -1.0
    }

    private let stages: [Stage]
    private let state: Mutex<State>
    private let send: @Sendable (BuildProgress) -> Void
    private let start = ContinuousClock.now

    init(_ stages: [Stage], times: BuildTimes, send: @escaping @Sendable (BuildProgress) -> Void) {
        (self.stages, self.send) = (stages, send)
        state = Mutex(State(clock: BuildClock(stages.map { times.stage($0.name, version: $0.version) }, at: 0), times: times, text: stages.first?.text ?? ""))
    }

    private var now: Double { let passed = (ContinuousClock.now - start).components; return Double(passed.seconds) + Double(passed.attoseconds) / 1e18 }

    var hasTouchedDrive: Bool { state.withLock { $0.hasTouchedDrive } }

    /// From here on the drive isn't what it was before.
    func touchDrive() { state.withLock { $0.hasTouchedDrive = true }; tick() }

    /// A stage begins, and the one before it is over.
    func begin(_ name: String, text: String? = nil) {
        guard let index = stages.firstIndex(where: { $0.name == name }) else { return }
        let now = now, text = text ?? stages[index].text
        let isNew = state.withLock { state in
            defer { state.text = text }
            guard index > state.index else { return state.text != text }
            end(&state, now)
            state.clock.begin(index, at: now)
            (state.index, state.began) = (index, now)
            return true
        }
        if isNew { tick() }
    }

    /// How much of the present stage is done. It comes with every piece, far more often than anybody can see.
    func report(_ share: Double) {
        let now = now
        let isDue = state.withLock { state in
            state.clock.report(share, at: now)
            return now - state.sent >= 0.25
        }
        if isDue { tick() }
    }

    /// All is done: the last stage's time counts as well, unless the user has cut it short.
    func finish(isVerified: Bool = true) {
        let now = now
        state.withLock { state in if isVerified { end(&state, now) } else { state.wasNotVerified = true } }
        tick()
    }

    func tick() {
        let now = now
        send(state.withLock { state in
            let progress = state.clock.progress(at: now)
            state.sent = now
            return BuildProgress(stage: state.text, fraction: progress.share, secondsRemaining: progress.rest, touchesDrive: state.hasTouchedDrive, isVerifying: stages.indices.contains(state.index) && stages[state.index].isVerifying, wasNotVerified: state.wasNotVerified)
        })
    }

    private func end(_ state: inout State, _ now: Double) {
        let stage = stages[state.index]
        state.times.set(now - state.began, for: stage.name, version: stage.version)
    }
}

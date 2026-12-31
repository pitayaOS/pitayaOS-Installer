import Foundation
import Synchronization
import Testing
@testable import pitayaOS_Installer

/// The bar and the remaining time: the bar has to keep moving while a drive is written.
struct BuildClockTests {
    /// Goes through the seconds of a build. `real`: what each stage takes. `share`: how much of a stage is done after so much of its time; nil for one that says nothing.
    private func run(_ stages: [BuildClock.Stage], real: [Double], share: (Int, Double) -> Double? = { _, _ in nil }) -> [(time: Double, share: Double, rest: Double)] {
        var clock = BuildClock(stages, at: 0), seen: [(time: Double, share: Double, rest: Double)] = [], began = 0.0
        for (index, length) in real.enumerated() {
            clock.begin(index, at: began)
            for second in stride(from: 0, to: length, by: 1) {
                if let share = share(index, second / length) { clock.report(share, at: began + second) }
                let progress = clock.progress(at: began + second)
                seen.append((began + second, progress.share, progress.rest))
            }
            began += length
        }
        return seen
    }

    private func isSteady(_ seen: [(time: Double, share: Double, rest: Double)]) -> Bool { zip(seen, seen.dropFirst()).allSatisfy { $0.share <= $1.share } && seen.allSatisfy { $0.share < 1 && $0.rest >= 0 } }

    /// An example: three minutes for the build, 23 for the drive.
    @Test func theBarStandsForTime() {
        let stages = [BuildClock.Stage(expected: 180, isMeasured: true), .init(expected: 1400, isTransfer: true)], seen = run(stages, real: [180, 1400]) { $0 == 1 ? $1 : nil }
        #expect(isSteady(seen))
        for progress in seen {
            let part = progress.time / 1580
            #expect(abs(progress.share - part) < 0.03 && abs(progress.rest - (1580 - progress.time)) < 60, "after \(progress.time) s: \(progress.share), \(progress.rest) s")
        }
        // It moves all the time, also in the middle of the writing
        #expect(zip(seen, seen.dropFirst(10)).allSatisfy { $1.share > $0.share || $1.share > 0.99 })
    }

    /// A drive that is twice as slow as thought: after half a minute the time says so, and the bar doesn't go back.
    @Test func theBytesSayHowLong() {
        let stages = [BuildClock.Stage(expected: 100, isMeasured: true), .init(expected: 700, isTransfer: true)], seen = run(stages, real: [100, 1400]) { $0 == 1 ? $1 : nil }
        #expect(isSteady(seen))
        // Too far ahead, it goes on more slowly, but it goes on
        #expect(zip(seen, seen.dropFirst(10)).allSatisfy { $1.share > $0.share || $1.share > 0.99 })
        for progress in seen where progress.time > 200 { #expect(abs(progress.rest - (1500 - progress.time)) < 90, "after \(progress.time) s: \(progress.rest)") }
    }

    /// Every few seconds four times faster and slower, as drives are: nobody should see 12, 14, 11, 13 minutes.
    @Test func theTimeDoesNotJump() {
        let seen = run([.init(expected: 1200, isTransfer: true)], real: [1200]) { _, done in done + 0.0008 * sin(done * 1200 * 0.785) }
        #expect(isSteady(seen))
        let rises = zip(seen, seen.dropFirst()).count { $1.rest > $0.rest + 1 }
        #expect(rises <= 3, "\(rises) times longer than before")
    }

    @Test func aDriveThatStopsIsNoticed() {
        var clock = BuildClock([.init(expected: 1000, isTransfer: true)], at: 0)
        for second in 0..<300 { clock.report(Double(second) / 1000, at: Double(second)) }
        let before = clock.progress(at: 299), after = clock.progress(at: 500)
        #expect(after.rest > before.rest * 2 && after.share >= before.share)
    }

    /// Four times slower than ours: after the first stage all others are expected to be, but not the cable.
    @Test func aSlowerMacIsNoticed() {
        let stages = [BuildClock.Stage(expected: 60), .init(expected: 300), .init(expected: 1000, isTransfer: true)]
        var clock = BuildClock(stages, at: 0)
        #expect(clock.progress(at: 0).rest == 1360)
        clock.begin(1, at: 240)
        #expect(abs(clock.progress(at: 240).rest - 2200) < 1)
        // What was measured here is known already
        var own = BuildClock([.init(expected: 60), .init(expected: 300, isMeasured: true)], at: 0)
        own.begin(1, at: 240)
        #expect(abs(own.progress(at: 240).rest - 300) < 1)
    }

    /// A stage that takes three times as long: the bar gets slower, but never stands still and never says that it is over.
    @Test func aStageMayTakeLonger() {
        let seen = run([.init(expected: 100, isMeasured: true), .init(expected: 100, isMeasured: true)], real: [300, 100])
        #expect(isSteady(seen) && zip(seen, seen.dropFirst(20)).allSatisfy { $1.share > $0.share || $1.share > 0.99 })
        #expect(seen[299].rest >= 100, "the next one is still to come")
    }

    @Test func timesAreKeptForTheSameVersion() throws {
        let file = URL.temporaryDirectory.appending(path: "times-\(UUID().uuidString).json"); defer { try? FileManager.default.removeItem(at: file) }
        #expect(BuildTimes(file).stage("xnu", version: "a") == .init(expected: 65))
        var times = BuildTimes(file)
        times.set(400, for: "xnu", version: "a")
        times.set(900, for: BuildTimes.writing(inBoard: true))
        let next = BuildTimes(file)
        #expect(next.stage("xnu", version: "a") == .init(expected: 400, isMeasured: true) && next.stage("xnu", version: "b") == .init(expected: 65))
        #expect(next.stage(BuildTimes.writing(inBoard: true)) == .init(expected: 900, isMeasured: true, isTransfer: true) && next.stage("something new").expected == 10)
        // The form of older versions of the app
        try Data(#"{"xnu": 16.0}"#.utf8).write(to: file)
        #expect(BuildTimes(file).entries.isEmpty)
        // Every stage that the app itself has is known
        for name in InstallerBuild.stages + [true, false].flatMap({ [BuildTimes.writing(inBoard: $0), BuildTimes.verifying(inBoard: $0)] }) { #expect(BuildTimes.ours[name] != nil, "\(name)") }
        for project in try Distribution.load(from: Distribution.bundled).macOS.flatMap(\.projects) where project.steps != nil || project.maker != nil { #expect(BuildTimes.ours[project.name] != nil, "\(project.name)") }
    }

    @Test func theAppHearsOfIt() {
        let file = URL.temporaryDirectory.appending(path: "times-\(UUID().uuidString).json"); defer { try? FileManager.default.removeItem(at: file) }
        let heard = Mutex<[BuildProgress]>([])
        let reporter = BuildReporter([.init(name: "a", text: "Building a", version: "1"), .init(name: "w", text: "Writing to the drive"), .init(name: "v", text: "Verifying", isVerifying: true)], times: BuildTimes(file)) { progress in heard.withLock { $0.append(progress) } }
        reporter.begin("a", text: "Downloading a")
        reporter.begin("a")
        reporter.begin("w")
        // The image is ready, but nothing is written yet
        #expect(!reporter.hasTouchedDrive && heard.withLock { $0.last?.touchesDrive } == false)
        reporter.touchDrive()
        for piece in 0..<5000 { reporter.report(Double(piece) / 10_000) }
        let count = heard.withLock { $0.count }
        #expect(count < 60, "\(count) reports: one for every piece is too many for the window")
        #expect(reporter.hasTouchedDrive && heard.withLock { $0.last?.touchesDrive } == true)
        #expect(heard.withLock { $0.allSatisfy { !$0.isVerifying && !$0.wasNotVerified } })
        reporter.begin("v")
        #expect(heard.withLock { $0.last?.isVerifying } == true)
        // Cut short: the last page has to know it, and the time says nothing for the next build
        reporter.finish(isVerified: false)
        #expect(heard.withLock { $0.last?.wasNotVerified } == true)
        #expect(heard.withLock { $0.map(\.stage) }.starts(with: ["Downloading a", "Building a", "Writing to the drive"]))
        #expect(Set(BuildTimes(file).entries.keys) == ["a", "w"])
    }
}

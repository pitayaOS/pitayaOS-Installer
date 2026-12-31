import Foundation
import Synchronization

nonisolated struct BuildProgress: Hashable, Sendable {
    var stage: String
    /// From 0 to 1.
    var fraction: Double
    var secondsRemaining: Double?
    /// From here on the drive isn't what it was before.
    var touchesDrive = false
    /// Whether it is reading the drive back, which the user can cut short.
    var isVerifying = false
    /// Whether the user has done so.
    var wasNotVerified = false

    var timeText: String {
        guard let secondsRemaining else { return "Calculating time remaining…" }
        let minutes = Int((secondsRemaining / 60).rounded())
        return switch minutes {
        case ..<1: "Less than a minute remaining"
        case 1: "About a minute remaining"
        default: "About \(minutes) minutes remaining"
        }
    }
}

/// Builds what the plan says, and writes it to its destination. The app knows nothing else about how that is done.
nonisolated protocol BuildEngine: Sendable {
    /// True if nothing is really built. The app then says so.
    var isSimulated: Bool { get }

    /// False if it only builds the parts and touches no drive. The app then says so, and doesn't ask whether a drive may be erased.
    func makesInstaller(for plan: BuildPlan) -> Bool

    /// Ends without an error only if all is done. Ending the task that reads it cancels the build.
    func build(_ plan: BuildPlan) -> AsyncThrowingStream<BuildProgress, any Error>

    /// Ends reading the drive back. What is written stays, and the build goes on to its end.
    func skipVerification()
}

nonisolated extension BuildEngine {
    func skipVerification() {}
}

/// A word from the window to a build that is running.
nonisolated final class SkipFlag: Sendable {
    private let isSet = Mutex(false)
    var value: Bool { get { isSet.withLock { $0 } } set { isSet.withLock { $0 = newValue } } }
}

/// Goes through the steps of a build without doing any of them. It opens no file and no drive.
nonisolated struct SimulatedBuildEngine: BuildEngine {
    var seconds: Double = 40
    /// Fails at this stage, to try the page for it.
    var failingStage: String?

    private let skip = SkipFlag()

    init(seconds: Double = 40, failingStage: String? = nil) { (self.seconds, self.failingStage) = (seconds, failingStage) }

    var isSimulated: Bool { true }
    func makesInstaller(for plan: BuildPlan) -> Bool { true }
    func skipVerification() { skip.value = true }

    struct Failure: LocalizedError {
        let stage: String
        var errorDescription: String? { "The simulated build stopped at “\(stage)”." }
    }

    static func stages(for plan: BuildPlan) -> [(name: String, weight: Double)] {
        let last: [(String, Double)] = switch plan.destination {
        case .drive: [(InstallerBuild.writingText, 6), (InstallerBuild.verifyingText, 6)]
        case .images: [("Creating the disk image", 6)]
        }
        return plan.projects.map { ("Building \($0.project.name)", 1) } + [("Building the kernel collection", 2)] + last
    }

    func build(_ plan: BuildPlan) -> AsyncThrowingStream<BuildProgress, any Error> {
        AsyncThrowingStream { continuation in
            skip.value = false
            let task = Task {
                do {
                    let stages = Self.stages(for: plan), total = stages.map(\.weight).reduce(0, +), ticks = 20
                    var done = 0.0
                    for stage in stages {
                        let isVerifying = stage.name == InstallerBuild.verifyingText
                        for tick in 0..<ticks where !(isVerifying && skip.value) {
                            let fraction = (done + stage.weight * Double(tick) / Double(ticks)) / total
                            continuation.yield(BuildProgress(stage: stage.name, fraction: fraction, secondsRemaining: fraction == 0 ? nil : seconds * (1 - fraction), touchesDrive: isVerifying || stage.name == InstallerBuild.writingText, isVerifying: isVerifying))
                            try await Task.sleep(for: .seconds(seconds * stage.weight / total / Double(ticks)))
                            if stage.name == failingStage { throw Failure(stage: stage.name) }
                        }
                        done += stage.weight
                    }
                    if skip.value { continuation.yield(BuildProgress(stage: InstallerBuild.verifyingText, fraction: 1, touchesDrive: true, wasNotVerified: true)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

import Foundation

/// The film decoder's helper: a program on the installed macOS that reads the headers of HEVC films for the kext. BroadcomBCM2712 builds it together with the kext.
/// Both have to come from the same sources: an older helper doesn't hear of lost frames, and pictures would be wrong without an error.
nonisolated struct FilmHelper: Hashable, Sendable {
    let program: URL
    let launchdFile: URL

    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The film decoder’s helper can’t be used: \(what)" }
    }

    static let label = "io.xcr.BroadcomBCM2712HEVC.helper"
    /// Where both lie on the installed macOS.
    static let place = "Library/Application Support/BroadcomBCM2712HEVC/helper", launchdPlace = "Library/LaunchDaemons/\(label).plist"
    /// Among the built parts.
    static let programName = "helper", launchdName = "\(label).plist"

    /// On the board nobody would see why films stay with the processor.
    func check() throws {
        guard let job = try? PropertyListSerialization.propertyList(from: Data(contentsOf: launchdFile), format: nil) as? [String: Any], job["Label"] as? String == Self.label, job["ProgramArguments"] as? [String] == ["/\(Self.place)"] else {
            throw Failure(what: "its launchd file names another program.")
        }
        guard SetupPackage.isSigned(program) else { throw Failure(what: "its program has no valid signature.") }
    }
}

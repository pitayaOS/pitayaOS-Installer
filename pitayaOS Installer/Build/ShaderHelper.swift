import Foundation

/// A small program of the graphics driver's that compiles ahead what macOS 27's setup can't wait for: the lettering of its farewell. Compiled when it is asked for, it comes after the animation has ended, and Setup Assistant stops with an error.
/// launchd starts it as root at each start; what is compiled already it finds. BroadcomV3D71 builds it together with the graphics files.
nonisolated struct ShaderHelper: Hashable, Sendable {
    let program: URL
    let launchdFile: URL

    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { "The program that compiles ahead for macOS’s setup can’t be used: \(what)" }
    }

    static let label = "io.xcr.BroadcomV3D71Ahead"
    /// Where both lie on the installed macOS.
    static let place = "Library/Application Support/BroadcomV3D71Ahead/BroadcomV3D71Ahead", launchdPlace = "Library/LaunchDaemons/\(label).plist"
    /// Among the built parts. The first is also the name of the part.
    static let programName = "BroadcomV3D71Ahead", launchdName = "\(label).plist"

    /// On the board only the end of the setup would show that it doesn't run.
    func check() throws {
        guard let job = try? PropertyListSerialization.propertyList(from: Data(contentsOf: launchdFile), format: nil) as? [String: Any], job["Label"] as? String == Self.label, job["ProgramArguments"] as? [String] == ["/\(Self.place)"], job["RunAtLoad"] as? Bool == true else {
            throw Failure(what: "its launchd file names another program, or doesn’t start it.")
        }
        guard SetupPackage.isSigned(program) else { throw Failure(what: "its program has no valid signature.") }
    }
}

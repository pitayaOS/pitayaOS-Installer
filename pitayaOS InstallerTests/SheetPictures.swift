import AppKit
import SwiftUI
import Testing
@testable import pitayaOS_Installer

/// Pictures of the sheets, to be looked at by a person: macOS takes none of a sheet from outside. Only if somebody names a folder: TEST_RUNNER_SHEET_PICTURES=/a/folder.
@MainActor struct SheetPictures {
    private static let folder = ProcessInfo.processInfo.environment["SHEET_PICTURES"].map { URL(filePath: $0) }

    private func take(_ name: String, _ view: some View) throws {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        try #require(picture.representation(using: .png, properties: [:])).write(to: try #require(Self.folder).appending(path: "\(name).png"))
    }

    /// The pages of a build onto a drive in a Raspberry Pi, which nobody can reach without one.
    @Test(.enabled(if: folder != nil)) func buildOntoADrive() async throws {
        let tests = InstallerModelTests(), model = tests.atDrives(engine: SimulatedBuildEngine(seconds: 6), [tests.drive(2, .ssd), tests.drive(3, .card, volumes: ["bootfs"], linux: true)])
        model.destination = .drive(2)
        model.goForward()
        func page(_ name: String, _ view: some View) throws { try take(name, view.frame(width: Metrics.window.width, height: Metrics.window.height)) }
        try page("page-summary", SummaryPage(model: model))
        model.startBuild()
        while !model.progress.isVerifying, model.step == .building { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        try page("page-verifying", BuildingPage(model: model))
        model.engine.skipVerification()
        while model.step == .building { try await Task.sleep(for: .milliseconds(20)) }
        try page("page-finished", FinishedPage(model: model))
    }

    @Test(.enabled(if: folder != nil)) func all() throws {
        let model = InstallerModel(engine: SimulatedBuildEngine())
        model.boardID = "pi5"
        try take("notice", NoticeSheet {})
        try take("feedback", FeedbackSheet(model: model))
        try take("pi", PiSheet(connection: model.pi))
        func drive(_ kind: Drive.BoardKind, _ size: Int64, _ volumes: [String], linux: Bool = false, macOS: [String] = [], problem: Drive.Problem? = nil) -> Drive {
            Drive(id: UInt64(size), bsdName: "disk9", name: kind.name, size: size, blockSize: 512, problem: problem, icon: nil, volumes: volumes, hasLinux: linux, macOS: macOS, inBoard: kind)
        }
        let drives = [drive(.ssd, 2_000_398_934_016, ["Macintosh HD"], macOS: ["Macintosh HD"]), drive(.ssd, 500_107_862_016, ["bootfs"], linux: true), drive(.card, 512_711_720_960, ["PHOTOS"], problem: .notNVMe), drive(.usb, 31_457_280_000, ["bootfs"], linux: true, problem: .notNVMe)]
        try take("cards", HStack(spacing: 5) {
            ForEach(drives, id: \.id) { drive in
                SelectionCard(title: drive.name, lines: ["\(drive.size.sizeText) total", drive.problem?.text ?? drive.contentsLine], isSelected: drive == drives[0], isAvailable: drive.problem == nil) {} picture: { DrivePicture(drive: drive) }
            }
        }.padding(10))
    }
}

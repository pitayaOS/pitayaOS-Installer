import Foundation
import Testing
@testable import pitayaOS_Installer

/// Parts that go onto the running macOS, Apple's kexts that have to stay out, and start arguments.
@MainActor struct FilesForMacOSTests {
    private let distribution = OldLists.distribution
    private var list: MacOSFile { distribution.macOS.first { $0.build == "25F71" }! }
    private var board: Board { distribution.boards.first { $0.id == "pi5" }! }
    private static let clash = "com.apple.driver.AppleVideoToolboxParavirtualization"

    private func plan(_ values: OptionValues, list: MacOSFile, appleKexts: [String]? = nil) -> BuildPlan {
        let needs = BuildNeeds(list: list, board: board, values: values)
        return BuildPlan(board: board, values: values, components: [:], needs: needs, sources: { _ in .release }, release: "0", isListedMacOS: true, appleKexts: appleKexts ?? list.appleKexts(for: needs.projects),
                         leaveOut: list.leaveOut, bootArguments: list.bootArguments, runsAnyProgram: true, destination: .images(ImageSettings()))
    }

    @Test func filmsAreAnOption() throws {
        let with = plan(["video": .toggle(true)], list: list), without = plan(["video": .toggle(false)], list: list)
        let parts = Set(with.projects.flatMap(\.parts)).subtracting(without.projects.flatMap(\.parts))
        #expect(parts == ["BroadcomBCM2712HEVC", "BroadcomBCM2712IOMMU", "HEVCHelper", "HEVCHelperJob"])
        #expect(with.bootArguments(for: .macOS).contains("hevc=decoder") && with.bootArguments(for: .macOS).contains("iommu=decoder") && !without.bootArguments(for: .macOS).contains("hevc=decoder"))
        #expect(with.advisedBootArguments == ["bcm2712-full-clocks=1"] && without.advisedBootArguments.isEmpty)
        // Those of the list itself, but not the ones for people who look for faults
        #expect(!with.bootArguments(for: .macOS).contains("-v"))
        let helper = try #require(with.files.first { $0.name == "helper" }).place
        #expect(helper.to == "/Library/Application Support/BroadcomBCM2712HEVC/helper" && helper.owner == "root:wheel" && helper.mode == "755" && helper.update == .beforeKernel)
        #expect(!without.files.contains { $0.name == "helper" } && without.files.contains { $0.name == "BroadcomV3D71MTLDriver.bundle" })
    }

    /// The project that has the decoder is always there: only the part decides.
    @Test func applesKextStaysOut() {
        let names = [Self.clash, "com.apple.filesystems.apfs"]
        let with = plan(["video": .toggle(true)], list: list, appleKexts: names), without = plan(["video": .toggle(false)], list: list, appleKexts: names)
        #expect(with.appleKexts == ["com.apple.filesystems.apfs"] && with.leftOut.map(\.identifier) == [Self.clash])
        #expect(without.appleKexts == names && without.leftOut.isEmpty)
    }

    @Test func everyPlaceIsGood() {
        for project in distribution.macOS.flatMap(\.projects) {
            for (part, place) in project.installs ?? [:] {
                #expect(project.builds.contains(part) && project.products?[part] != nil, "\(part)")
                #expect(FilesForMacOS.isPath(place.to) && place.mode.map(FilesForMacOS.isMode) ?? true, "\(part)")
            }
        }
    }

    @Test(arguments: ["/", "Library/a", "/Library/../a", "/a//b", "/a/", "/./a", "/a\nb", ""]) func badPlace(_ text: String) { #expect(!FilesForMacOS.isPath(text)) }
    @Test(arguments: ["7", "0755", "789", "rwx", "4755", ""]) func badRights(_ text: String) { #expect(!FilesForMacOS.isMode(text)) }

    @Test func filesLieWhereTheyBelong() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), manager = FileManager.default; defer { try? manager.removeItem(at: folder) }
        let plan = plan(["video": .toggle(true)], list: list), root = folder.appending(path: FilesForMacOS.folderName)
        for (name, _) in plan.files where name != "helper" && !name.hasSuffix(".plist") {
            try manager.createDirectory(at: folder.appending(path: "\(name)/Contents"), withIntermediateDirectories: true)
        }
        for (name, _) in plan.files where name == "helper" || name.hasSuffix(".plist") {
            try Data(name.utf8).write(to: folder.appending(path: name))
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appending(path: name).path)
        }
        try FilesForMacOS(plan: plan, parts: folder).make()
        func rights(_ path: String) throws -> Int? { try manager.attributesOfItem(atPath: root.appending(path: path).path)[.posixPermissions] as? Int }
        #expect(try rights("Library/Application Support/BroadcomBCM2712HEVC/helper") == 0o755)
        #expect(try rights("Library/LaunchDaemons/io.xcr.BroadcomBCM2712HEVC.helper.plist") == 0o644)
        #expect(manager.fileExists(atPath: root.appending(path: "Library/GPUBundles/BroadcomV3D71MTLDriver.bundle/Contents").path))
        #expect(manager.fileExists(atPath: root.appending(path: "Applications/Pi Settings.app/Contents").path))
        let text = try String(contentsOf: folder.appending(path: FilesForMacOS.listName), encoding: .utf8)
        #expect(text.contains("root:wheel  755    /Library/Application Support/BroadcomBCM2712HEVC/helper\n") && text.contains("any         as is  /Applications/Pi Settings.app\n"))
        #expect(text.contains("iommu=decoder\n") && text.contains("Advised:\nbcm2712-full-clocks=1\n") && !text.contains(folder.path))
        // A second time: the places are taken
        #expect(throws: FilesForMacOS.Failure.self) { try FilesForMacOS(plan: plan, parts: folder).make() }
    }
}

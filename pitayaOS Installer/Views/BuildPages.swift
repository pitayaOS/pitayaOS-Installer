import AppKit
import SwiftUI

struct SummaryPage: View {
    let model: InstallerModel
    @State private var isConfirming = false
    /// A whole system on the drive is more than files: it gets a question of its own.
    @State private var isConfirmingSystem = false
    @State private var showsMissing = false
    @State private var showsProtection = false

    var body: some View {
        let plan = model.makePlan()
        PageLayout(subtitle: plan.map(subtitle) ?? "") {
            if let plan {
                ScrollBox {
                    ForEach(sections(plan), id: \.title) { section in
                        Text(section.title)
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // The next heading has to be seen at the edge: there is more below
                            .padding(.top, section.title == "Build" ? 4 : 12).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(row.0).foregroundStyle(.secondary).frame(width: 170, alignment: .leading)
                                Text(row.1).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(size: 13))
                            .padding(.vertical, 4)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        } footer: {
            if let plan, !plan.weaknesses.isEmpty {
                Label("This system will be less protected than a Mac.", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                Button("Learn More") { showsProtection = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsProtection) { ProtectionNote(weaknesses: plan.weaknesses) }
            }
            Spacer()
            if !model.makesInstaller, let missing = plan?.board.blocking, !missing.isEmpty {
                Button("What’s Missing") { showsMissing = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsMissing) { MissingList(missing: missing) }
            }
        } buttons: {
            Button("Back") { model.goBack() }
                .keyboardShortcut(.cancelAction)
            Button(!model.makesInstaller ? "Build" : model.selectedDrive != nil ? "Install" : "Create Image") {
                guard model.filesAreThere() else { return }
                if model.makesInstaller, let plan, plan.erasesDrive || !plan.weaknesses.isEmpty { isConfirming = true } else { model.startBuild() }
            }
            .disabled(!model.canContinue)
        }
        .alert(plan?.question ?? "", isPresented: $isConfirming, presenting: plan) { plan in
            Button(plan.erasesDrive ? "Erase and Install" : "Create Image", role: plan.erasesDrive ? .destructive : nil) {
                if plan.systemQuestion == nil { model.startBuild() } else { Task { isConfirmingSystem = true } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text($0.warning)
        }
        .alert(plan?.systemQuestion?.title ?? "", isPresented: $isConfirmingSystem, presenting: plan?.systemQuestion) { question in
            // Return does nothing here: nobody may get through both questions with one key
            Button(question.button, role: .destructive) { model.startBuild() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text($0.text)
        }
    }

    private func subtitle(_ plan: BuildPlan) -> String {
        if !model.makesInstaller {
            return "The parts of pitayaOS will be built. An installer can’t be made from them yet."
        }
        return switch plan.destination {
        case .drive(let drive): "pitayaOS will be built for \(plan.board.name) and written to the \(drive.nameInText)."
        case .images: "A disk image will be created for \(plan.board.name)."
        }
    }

    private func sections(_ plan: BuildPlan) -> [(title: String, rows: [(String, String)])] {
        var build = [("Board", plan.board.name), ("Release", "pitayaOS \(plan.release)" + (model.distribution.map { ", " + $0.place.prefix(1).lowercased() + $0.place.dropFirst() } ?? ""))]
        let unpublished = model.unpublished, unbuildable = model.unbuildable.filter { !unpublished.contains($0) }
        if !unpublished.isEmpty { build.append(("Not published yet", "\(unpublished.formatted()). Choose folders for them on this Mac, under Components, “Versions…”")) }
        if !unbuildable.isEmpty { build.append(("Can’t be built yet", "This release doesn’t say how: \(unbuildable.formatted())")) }
        switch plan.destination {
        case .drive(let drive):
            build.append(("Drive", "\(drive.name), \(drive.size.sizeText) (\(drive.bsdName)). \(drive.contentsLine)"))
        case .images(let images):
            build.append(("Drive size", "\((images.bytes ?? 0).formatted()) bytes, \(images.sectorSize.formatted(.number.grouping(.never)))-byte sectors"))
            build.append(("Save in", images.folder.path(percentEncoded: false).abbreviatingHome))
        }
        // Whatever is chosen here is what the drivers are built for. Apple's installer decides itself
        if model.makesInstaller { if let macOS = plan.components[.macOS] { build.append(("Installs", "\(macOS.title)")) } }
        let changes = model.listsChanges
        return [
            ("Build", build),
        ] + (changes.isEmpty ? [] : [("Changed since this app was made", changes)]) + [
            ("Settings for macOS", [("After its setup", plan.firstSettings.isEmpty ? "Nothing is set" : plan.firstSettings.summary)] + (model.leavesOutWiFi ? [("Wi-Fi", "Not included: a disk image must not contain a Wi-Fi key")] : [])),
            ("Options", plan.board.options.compactMap { option in plan.options[option.id].map { (option.title, option.describe($0)) } }),
            ("Components", ComponentKind.allCases.compactMap { kind in plan.components[kind].map { (kind.title, $0.title) } }),
            ("Versions", plan.projects.map { ($0.project.name, $0.source.path ?? $0.source.title(for: $0.project)) }),
        ]
    }
}

extension BuildPlan {
    static let protectionAdvice = "Open only what you trust, and don’t keep anything on it that must stay private."

    /// Any external drive can be written, but the loader looks for NVMe drives only.
    static func driveAdvice(_ board: Board) -> String { "\(board.name) starts only from an NVMe drive on its PCI Express connector, not from a drive on its USB ports." }

    /// Asked by itself, after the first question: a whole system is on the drive, or something that this Mac can't show. Nil: there is none.
    var systemQuestion: (title: String, text: String, button: String)? {
        guard case .drive(let drive) = destination else { return nil }
        if !drive.macOS.isEmpty {
            return ("The \(drive.nameInText) contains macOS (\(drive.macOS.map { "“\($0)”" }.formatted())). Erase it?", "All accounts, apps, settings, and files in it will be deleted. If you still need any of them, copy them first.", "Erase macOS")
        }
        let unseen = "This Mac can’t show those files. If you still need any, start your Raspberry Pi from this drive and copy them first."
        if let system = drive.otherSystem { return ("The \(drive.nameInText) contains \(system). Erase it?", "The system and all files in it will be deleted. \(unseen)", "Erase \(system)") }
        if drive.hasUnknown { return ("The \(drive.nameInText) contains data that this Mac can’t read. Erase it?", "It may be encrypted, or belong to another system. \(unseen)", "Erase Everything") }
        if !drive.hasPartitions { return ("The \(drive.nameInText) has no partitions that this Mac can see. Erase it?", "It’s either new, or another system uses the whole drive. \(unseen)", "Erase Everything") }
        return nil
    }

    var question: String {
        if case .drive(let drive) = destination { return "Everything on the \(drive.nameInText) will be erased." }
        return "This system will be less protected than a Mac."
    }

    /// For a board without the option it is a part of it, and nobody has to hear of it.
    var neededChip: String? {
        guard settingsPlace == .chip, board.options.contains(where: { $0.id == "nvram" }) else { return nil }
        return "Your \(board.name) must have a W25Q128 flash chip connected to its header. Without the chip, macOS can’t be installed."
    }

    /// Short, so that the one sentence that matters is read. What is less protected stands behind Learn More on the same page.
    var warning: String {
        var parts: [String] = []
        if case .drive(let drive) = destination {
            parts.append((["\(drive.size.sizeText), \(drive.bsdName)."] + [drive.contents].compactMap(\.self) + ["You can’t undo this. Your Mac’s own drive isn’t affected."]).joined(separator: " "))
            // Over a cable nobody can see whether it is there, and without it the installation ends in the middle
            if let chip = neededChip { parts.append(chip) }
            if !drive.isInBoard { parts.append(Self.driveAdvice(board)) }
        } else if settingsPlace == .partition {
            parts.append("Writing the image to a drive later erases everything on that drive.")
        }
        if !weaknesses.isEmpty { parts.append("The new system will be less protected than a Mac. Don’t keep anything private on it.") }
        return parts.joined(separator: "\n\n")
    }
}

private struct ProtectionNote: View {
    let weaknesses: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Less protected than a Mac").font(.system(size: 13, weight: .semibold))
            ForEach(weaknesses, id: \.self) { weakness in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•").foregroundStyle(.secondary)
                    Text(weakness).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(BuildPlan.protectionAdvice).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }
}

/// Why no installer can be made yet, or what people should know of a board before they choose it.
struct MissingList: View {
    var title = "Before this can become an installer"
    var note: String?
    let missing: [BoardFile.Missing]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if let note { Text(note).fixedSize(horizontal: false, vertical: true) }
            ForEach(missing) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•").foregroundStyle(.secondary)
                    Text(item.what).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 12))
        .padding(16)
        .frame(width: 440, alignment: .leading)
    }
}

struct BuildingPage: View {
    let model: InstallerModel
    @State private var isStopping = false
    @State private var isSkipping = false

    var body: some View {
        PageLayout(subtitle: model.plan.map(subtitle) ?? "") {
            VStack(spacing: 0) {
                if let plan = model.plan {
                    if model.makesInstaller { DestinationPicture(destination: plan.destination).padding(.top, 14) } else { PartsPicture().padding(.top, 14) }
                }
                // A bar that stands still looks like an app that hangs: until there is something to show it moves by itself
                Group { if model.progress.fraction > 0 { ProgressView(value: model.progress.fraction) } else { ProgressView().progressViewStyle(.linear) } }
                    .frame(width: 300)
                    .padding(.top, 12)
                    .accessibilityLabel("Build progress")
                    .animation(.linear(duration: 0.5), value: model.progress.fraction)
                Text(model.progress.timeText).font(.system(size: 12)).monospacedDigit().padding(.top, 6)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(model.engine.isSimulated ? "Simulation: \(model.progress.stage)" : model.progress.stage).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.top, 3)
                Spacer(minLength: 0)
            }
        } footer: {
            // In the line that is kept free on every page: the button below doesn't move when this comes
            if model.progress.isVerifying { Button("Skip Verification…") { isSkipping = true }.buttonStyle(.link).frame(maxWidth: .infinity) }
        } buttons: {
            Button("Cancel") { isStopping = true }
                .keyboardShortcut(.cancelAction)
        }
        .alert("Do you want to skip the verification?", isPresented: $isSkipping) {
            Button("Keep Verifying", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Skip") { model.engine.skipVerification() }
        } message: {
            Text("The image has been written. Verifying it finds damage caused by a faulty cable or drive.")
        }
        .alert("Do you want to stop the build?", isPresented: $isStopping) {
            Button("Stop", role: .destructive) { model.cancelBuild() }
            Button("Keep Building", role: .cancel) {}
        } message: {
            Text(model.quitWarning)
        }
    }

    private func subtitle(_ plan: BuildPlan) -> String {
        if !model.makesInstaller { return "The parts of pitayaOS are being built for \(plan.board.name)." }
        return switch plan.destination {
        case .drive(let drive): "The pitayaOS installer is being created for the \(drive.nameInText)."
        case .images: "The disk image is being created for \(plan.board.name)."
        }
    }
}

/// What to do with the drive, and what to expect of the board, beside each other.
struct NextSteps: View {
    let steps: [String]

    /// What the hardware can't do better, so that nobody takes it for a fault. Only what was measured, or what the board doesn't have. What our drivers lack stands under Known Limitations.
    /// While a drive is locked, macOS draws without the graphics chip: at 4K the page was as good as frozen.
    /// The sources have no ready-made graphics programs: each is compiled when it is first used
    static let expectations = [
        "The graphics chip is much weaker than a Mac’s. On a 4K monitor, large windows and glass effects aren’t smooth.",
        "The video chip can play only H.265. The processor has to play all other videos, and in 4K they may stutter.",
        "There is no Neural Engine, which Macs use for AI features.",
        "You can use FileVault. Its password page is drawn without the graphics chip and can react slowly.",
        "The desktop can be slow for the first few minutes.",
    ]

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            column("What to Do Now", steps) { "\($0 + 1)." }
            column("What to Expect", Self.expectations) { _ in "•" }
        }
        .padding(.top, 3)
    }

    private func column(_ title: String, _ lines: [String], mark: @escaping (Int) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(mark(index)).monospacedDigit().foregroundStyle(.secondary)
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 12))
        .frame(width: 356, alignment: .leading)
    }
}

struct FinishedPage: View {
    let model: InstallerModel

    var body: some View {
        if let plan = model.plan, let outcome = model.outcome {
            let text = Self.text(plan, outcome, makesInstaller: model.makesInstaller, hasTouchedDrive: model.hasTouchedDrive, isVerified: !model.wasNotVerified)
            ZStack {
                StatusPicture(symbol: text.symbol)
                    .frame(width: 156, height: 156)
                    .position(x: Metrics.middle, y: 166)
                Text(text.title).installerTitle().position(x: Metrics.middle, y: Metrics.title)
                PageLayout(subtitle: model.engine.isSimulated ? "This was a simulation: nothing was built, and nothing was written." : text.subtitle) {
                    VStack(spacing: 0) {
                        if case .failed(let message, _) = outcome {
                            if model.makesInstaller { DestinationPicture(destination: plan.destination).padding(.top, 10) } else { PartsPicture().padding(.top, 10) }
                            // The reason first, and then what it means
                            Text(message).font(.system(size: 12)).multilineTextAlignment(.center).lineLimit(3).textSelection(.enabled).help(message).padding(.top, 8)
                            Text(text.steps.joined(separator: " ")).font(.system(size: 12, weight: .medium)).multilineTextAlignment(.center).padding(.top, 6)
                        } else if model.makesInstaller {
                            // Needed an hour later, at another screen: the same steps are in the README
                            NextSteps(steps: text.steps)
                        } else {
                            PartsPicture().padding(.top, 14)
                            Text(text.steps.joined(separator: " ")).font(.system(size: 12)).padding(.top, 8)
                        }
                        Spacer(minLength: 0)
                    }
                } footer: {
                    if outcome == .done, model.makesInstaller { Button("Read These Steps on GitHub") { NSWorkspace.shared.open(Feedback.help) }.buttonStyle(.link); Spacer().frame(width: 8) }
                    Button(outcome == .done ? "Send Feedback…" : "Report This Problem…") { model.helpSheet = .feedback }.buttonStyle(.link)
                } buttons: {
                    if case .failed(_, let log) = outcome {
                        Button("Quit") { NSApplication.shared.terminate(nil) }
                        if let log { Button("Show Log") { NSWorkspace.shared.open(log) } }
                        Button("Back") { model.returnToSummary() }
                            .buttonStyle(InstallerButtonStyle(isProminent: true))
                            .keyboardShortcut(.defaultAction)
                    } else {
                        if !model.makesInstaller {
                            Button("Show in Finder") { NSWorkspace.shared.open(WorkFolder.standard.parts) }
                        } else if case .images(let settings) = plan.destination {
                            Button("Show in Finder") { NSWorkspace.shared.open(settings.folder) }
                        }
                        Button("Quit") { NSApplication.shared.terminate(nil) }
                            .buttonStyle(InstallerButtonStyle(isProminent: true))
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
    }

    static func text(_ plan: BuildPlan, _ outcome: InstallerModel.Outcome, makesInstaller: Bool, hasTouchedDrive: Bool, isVerified: Bool = true) -> (symbol: String, title: String, subtitle: String, steps: [String]) {
        let again = "Go back to try again, or report the problem."
        if !makesInstaller {
            return outcome == .done
                ? ("checkmark", "The Parts Are Built", "The kernel and the drivers for \(plan.board.name) are ready.", ["They can’t be made into an installer yet. No drive was changed."])
                : ("exclamationmark", "The Build Failed", again, ["No drive was changed."])
        }
        // An update brings a kernel collection of Apple's and another build: nobody knows whether the board then starts.
        // Apple's servers approve each installation, and the start page has only been seen at the first HDMI port
        let cables = "Connect a network cable, and a monitor to the HDMI port next to the USB-C port."
        var steps = [
            "Connect its power supply. It starts by itself.",
            "In Recovery, open Reinstall macOS and choose “Macintosh HD”. This takes about an hour.",
            "In Apple’s setup, choose Only Download Automatically. Don’t install macOS updates yet.",
        ]
        if let other = plan.startsFirst {
            // Raspberry Pi's own order asks the card first, and nobody should have to take anything out
            steps.append("If it starts from its \(other == .card ? "SD card" : "USB drive") instead, put the SSD first in the boot order with raspi-config in Raspberry Pi OS.")
        }
        return switch (outcome, plan.destination) {
        case (.failed, .drive):
            ("exclamationmark", "The Installer Couldn’t Be Created", again, [hasTouchedDrive ? "The drive is incomplete. Don’t start your \(plan.board.name) from it." : "Nothing on the drive was changed."])
        case (.failed, .images):
            ("exclamationmark", "The Disk Image Couldn’t Be Created", again, ["Nothing was saved."])
        case (.done, .drive(let drive)):
            ("power", "Your Drive Is Ready", isVerified ? "Now start the pitayaOS installer on your \(plan.board.name)." : "The image wasn’t verified. If the installer doesn’t start, create it again.",
             ["\(drive.isInBoard ? "Unplug the cable from your \(plan.board.name)" : "Connect the drive to the PCI Express connector of your \(plan.board.name)"). \(cables)"] + steps)
        case (.done, .images(let images)):
            ("checkmark", "Your Disk Image Is Ready", "It’s in “\(images.folder.lastPathComponent)” and fits a drive of exactly \((images.bytes ?? 0).formatted()) bytes.",
             ["Write the disk image to the drive, and connect the drive to your \(plan.board.name). \(cables)"] + steps)
        }
    }
}

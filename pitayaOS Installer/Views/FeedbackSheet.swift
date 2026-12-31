import AppKit
import SwiftUI

/// Once for each version of the app, behind the first page: what this is, and where to report what goes wrong.
struct NoticeSheet: View {
    /// Nil: it was opened from the menu, and there is nothing to agree to.
    var onContinue: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "flask").font(.system(size: 24)).foregroundStyle(.secondary)
                Text("pitayaOS Is Experimental").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            }
            Text("pitayaOS is a project for fun. Some things may not work, or may take more than one try. Don’t use it for a server or for anything you can’t afford to lose. It’s provided **as is, without any warranty**, under the [Apache License 2.0](\(Feedback.license.absoluteString)).")
            Text("The drive you choose will be erased. Back up anything on it that you want to keep.")
            Text("pitayaOS isn’t affiliated with Apple or Raspberry Pi Ltd.")
            Text("If you find a problem, choose Help > Send Feedback at any time, or [open an issue on GitHub](\(Feedback.issues.absoluteString)).")
            HStack {
                Spacer()
                if let onContinue {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Continue") { dismiss(); onContinue() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 4)
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 460)
        .onExitCommand { dismiss() }
    }
}

struct FeedbackSheet: View {
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: Feedback.Kind
    @State private var hasLog: Bool
    @State private var showedLog = false
    /// As it was when the sheet opened: a build may go on behind it.
    private let feedback: Feedback

    init(model: InstallerModel) {
        self.model = model
        feedback = model.feedback
        let failed = if case .failed = model.outcome, model.step == .finished { true } else { false }
        _kind = State(initialValue: failed || model.distributionProblem != nil ? .failed : .board)
        _hasLog = State(initialValue: model.failedLog != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send Feedback").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            Picker("What is it about?", selection: $kind) { ForEach(Feedback.Kind.allCases) { Text($0.title).tag($0) } }
                .labelsHidden().pickerStyle(.radioGroup)
            Text("This opens a form on GitHub in your browser with the information below. Nothing is sent until you submit it there. Anyone can read it after that.")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(kind == .idea ? Array(feedback.rows.prefix(2)) : feedback.rows, id: \.0) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(row.0).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
                            Text(row.1).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.system(size: 11)).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 130).background(Color.installerBox).border(Color.installerBoxBorder)
            if hasLog {
                Text(showedLog ? "The log is shown in Finder. Look through it, then drag it into the form." : "The log helps the most. The app removes names, addresses, and serial numbers from a copy, but look through it before you attach it.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                if hasLog {
                    Button("Show Log in Finder") {
                        if let copy = model.cleanedLog() { NSWorkspace.shared.activateFileViewerSelecting([copy]); showedLog = true } else { hasLog = false }
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open GitHub") { NSWorkspace.shared.open(feedback.address(kind)); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 500)
    }
}

/// The Help menu. The steps for the Raspberry Pi are needed when this Mac may be far away, so they are on the web as well.
struct HelpCommands: Commands {
    let model: InstallerModel

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("pitayaOS Installer Help") { NSWorkspace.shared.open(Feedback.help) }.keyboardShortcut("?", modifiers: .command)
            Divider()
            Button("Send Feedback…") { show(.feedback) }
            Button("About This Experimental Version") { show(.notice) }
        }
    }

    /// Two sheets can't stand on one window.
    private func show(_ sheet: InstallerModel.HelpSheet) {
        guard let window = NSApplication.shared.windows.first(where: { $0.canBecomeMain }), window.attachedSheet == nil else { NSSound.beep(); return }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        model.helpSheet = sheet
    }
}

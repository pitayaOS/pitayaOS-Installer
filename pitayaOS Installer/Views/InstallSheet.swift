import AppKit
import SwiftUI

/// Says how to get a component, and starts it as far as the app can.
struct InstallSheet: View {
    let kind: ComponentKind
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss
    @State private var releases: [MacOSRelease]?
    @State private var isLoading = true
    @State private var release: MacOSRelease?
    @State private var hasFailed = false

    private var guide: InstallGuide {
        .guide(for: kind, xcode: model.selectedComponents[.xcode], macOS: model.selectedComponents[.macOS], release: release, needs: model.needs,
               hasHomebrew: FileManager.default.fileExists(atPath: "/opt/homebrew/bin/brew"))
    }

    var body: some View {
        let guide = guide
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: kind.symbol).font(.system(size: 24)).foregroundStyle(.secondary)
                Text("Get \(kind.title)").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            }
            if kind == .macOS { releasePicker }
            ForEach(Array(guide.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if guide.steps.count > 1 { Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary) }
                    Text(step).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if case .terminal(let command) = guide.action {
                Text(command)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            }
            if hasFailed { Text("Terminal couldn’t be opened. Copy the command and run it in Terminal yourself.").font(.system(size: 11)).foregroundStyle(.red) }
            HStack {
                if case .terminal(let command) = guide.action {
                    Button("Copy Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
                Spacer()
                EqualWidths(spacing: 8) {
                    if guide.action == nil { Button { dismiss() } label: { wide("Done") }.keyboardShortcut(.defaultAction) } else { Button { dismiss() } label: { wide("Cancel") }.keyboardShortcut(.cancelAction) }
                    switch guide.action {
                    case .terminal(let command):
                        Button { if InstallGuide.openTerminal(command) { dismiss() } else { hasFailed = true } } label: { wide("Run in Terminal") }.keyboardShortcut(.defaultAction)
                    case .open(let url, let title):
                        Button { NSWorkspace.shared.open(url); dismiss() } label: { wide(title) }.keyboardShortcut(.defaultAction)
                    case nil:
                        EmptyView()
                    }
                }
            }
            .padding(.top, 4)
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 460)
        .task {
            guard kind == .macOS else { return }
            releases = await MacOSRelease.available(model.majors)
            release = releases.flatMap { list in list.first(where: hasKit) ?? list.first }
            isLoading = false
        }
    }

    private func wide(_ title: String) -> some View { Text(title).frame(maxWidth: .infinity) }

    private func hasKit(_ release: MacOSRelease) -> Bool {
        model.found[.kernelDebugKit]?.contains { $0.build == release.build } == true
    }

    @ViewBuilder private var releasePicker: some View {
        if isLoading {
            HStack { ProgressView().controlSize(.small); Text("Asking Apple which releases there are…") }
        } else if let releases, !releases.isEmpty {
            Picker("Release:", selection: $release) {
                ForEach(releases) { Text("\($0.version) (\($0.build))\(hasKit($0) ? " — Kernel Debug Kit found" : "")").tag(Optional($0)) }
            }
            .buttonSizing(.flexible)
            if let release, !hasKit(release) {
                Text("You also need the Kernel Debug Kit for this build. Apple doesn’t publish one for every release, so look for it before you download macOS.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("Apple’s server didn’t answer, or offers no macOS \(model.majors.sorted().formatted(.list(type: .or))). Check the internet connection, then close this and click Get… again.").fixedSize(horizontal: false, vertical: true)
        }
    }
}

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Gets the radio chip's files: from Raspberry Pi's server, from the user, or not at all.
struct RadioFirmwareSheet: View {
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss
    @State private var work: Task<Void, Never>?
    @State private var isDownloading = false
    @State private var isTargeted = false
    @State private var problem: String?
    @State private var missing: [String] = []

    private var firmware: RadioFirmware { RadioFirmware(needs: model.needs) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: ComponentKind.radioFirmware.symbol).font(.system(size: 24)).foregroundStyle(.secondary)
                Text("Wi-Fi and Bluetooth").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            }
            Text("The board’s radio chip needs \(firmware.names.count) files from its maker. This app can’t bring them along, but it can download them from Raspberry Pi’s server (\(firmware.bytes.formatted(.byteCount(style: .file)))).")
                .fixedSize(horizontal: false, vertical: true)
            if let license = model.needs.firmwareLicense.flatMap(URL.init) {
                HStack(spacing: 4) {
                    Text("They have their own license.")
                    Link("Read the License", destination: license)
                }
            }
            dropField
            // Always the same height, so that nothing jumps
            Text(problem ?? " ").font(.system(size: 11)).foregroundStyle(.red).lineLimit(2, reservesSpace: true).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Button("Continue Without") { model.continueWithoutFirmware(); dismiss() }
                    .help("macOS then has no Wi-Fi and no Bluetooth. You can turn them on again under Options.")
                Spacer()
                EqualWidths(spacing: 8) {
                    Button { work?.cancel(); dismiss() } label: { wide("Cancel") }.keyboardShortcut(.cancelAction)
                    Button { choose() } label: { wide("Choose…") }.disabled(isDownloading)
                    Button { download() } label: { wide("Download") }.keyboardShortcut(.defaultAction).disabled(isDownloading || !firmware.canDownload)
                }
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 500)
        .onDisappear { work?.cancel() }
    }

    private var dropField: some View {
        VStack(spacing: 6) {
            if isDownloading {
                ProgressView().controlSize(.small)
                Text("Downloading from Raspberry Pi…")
            } else {
                Image(systemName: "square.and.arrow.down").font(.system(size: 20)).foregroundStyle(.secondary)
                Text(missing.isEmpty ? "Or drop the files here" : "Still missing: \(missing.formatted())").lineLimit(1).truncationMode(.middle)
                Text("The four files, a folder with them, or Raspberry Pi’s two packages (.deb)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 92)
        .background(isTargeted ? AnyShapeStyle(.selection.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.4)), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
        .dropDestination(for: URL.self) { items, _ in
            guard !isDownloading else { return false }
            add(items)
            return true
        } isTargeted: { isTargeted = $0 }
        .accessibilityElement(children: .combine)
    }

    private func wide(_ title: String) -> some View { Text(title).frame(maxWidth: .infinity) }

    private func download() {
        isDownloading = true
        run { try await $0.download() }
    }

    private func add(_ items: [URL]) { run { try await $0.add(items) } }

    private func run(_ action: @escaping @Sendable (RadioFirmware) async throws -> Void) {
        let firmware = firmware
        problem = nil
        work = Task {
            do {
                try await action(firmware)
                missing = firmware.missing
                if missing.isEmpty, await model.choose(firmware.folder, as: .radioFirmware) { dismiss() }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
            isDownloading = false
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose the four files, a folder with them, or Raspberry Pi’s two packages."
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { add(panel.urls) }
    }
}

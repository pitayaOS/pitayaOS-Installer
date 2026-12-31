import AppKit
import SwiftUI

/// What macOS on the board gets set by itself. Nothing changes until OK is clicked.
struct FirstSettingsSheet: View {
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings: FirstSettings

    init(model: InstallerModel) {
        self.model = model
        _settings = State(initialValue: model.firstSettings)
    }

    private var nameNote: String { settings.hostName.isEmpty ? "If empty, macOS chooses a name." : "On your network: \(settings.hostName).local" }

    private var remoteNote: String {
        switch settings.remoteLogin {
        case .off: "For Terminal from another computer."
        case .password: "With the password of your account there."
        case .key: "Only this key is accepted, not a password."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "gearshape").font(.system(size: 24)).foregroundStyle(.secondary)
                Text("Settings for macOS").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            }
            Text("Your Raspberry Pi applies these settings once, after you finish Apple’s setup. All of them are optional.")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            row("Computer Name", nameNote) {
                TextField("Computer Name", text: $settings.computerName, prompt: Text("Kitchen Pi")).textFieldStyle(.roundedBorder).autocorrectionDisabled()
            }
            row("Time Zone", settings.timeZone.isEmpty ? "Set by Apple’s setup." : "\(settings.timeZone), as on this Mac.") {
                Toggle("Time Zone", isOn: Binding { !settings.timeZone.isEmpty } set: { settings.timeZone = $0 ? TimeZone.current.identifier : "" }).toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .trailing)
            }
            row("Remote Login (SSH)", remoteNote) {
                Picker("Remote Login (SSH)", selection: $settings.remoteLogin) { ForEach(FirstSettings.RemoteLogin.allCases, id: \.self) { Text($0.title) } }.buttonSizing(.flexible)
            }
            // Always there, so that nothing jumps
            HStack(spacing: 8) {
                TextField("Public Key", text: $settings.publicKey, prompt: Text("ssh-ed25519 AAAA…")).textFieldStyle(.roundedBorder).font(.system(size: 11).monospaced()).autocorrectionDisabled()
                Button("Choose…") { choose() }
            }
            .disabled(settings.remoteLogin != .key)
            row("Screen Sharing (VNC)", "Others can only watch at first. To let them control the Raspberry Pi, allow it there in System Settings, General, Sharing.") {
                Toggle("Screen Sharing (VNC)", isOn: $settings.screenSharing).toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .trailing)
            }
            if model.offersWiFi {
                row("Wi-Fi", model.hasWiFi ? "Used only when this app writes the drive, not for a disk image. Until the first start, anyone who has the drive can read the Wi-Fi key." : "Wi-Fi and Bluetooth are switched off under Options.") {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Network", text: $settings.wifiName, prompt: Text("Network")).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                        SecureField("Password", text: $settings.wifiPassword, prompt: Text("Password")).textFieldStyle(.roundedBorder)
                        HStack(spacing: 6) {
                            Toggle("Only WPA3", isOn: $settings.isWPA3Only)
                            Text("Only WPA3").font(.system(size: 11)).accessibilityHidden(true)
                        }
                        .help("If the router takes nothing older than WPA3. The password itself then has to go onto the drive.")
                    }
                }
                .disabled(!model.hasWiFi)
            }
            Text(settings.problem ?? " ").font(.system(size: 11)).foregroundStyle(.red).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Spacer()
                EqualWidths(spacing: 8) {
                    Button { dismiss() } label: { wide("Cancel") }.keyboardShortcut(.cancelAction)
                    Button { model.firstSettings = settings; dismiss() } label: { wide("OK") }.keyboardShortcut(.defaultAction).disabled(settings.problem != nil)
                }
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 500)
    }

    private func wide(_ title: String) -> some View { Text(title).frame(maxWidth: .infinity) }

    private func row(_ title: String, _ note: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control().labelsHidden().frame(width: Metrics.control)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose your public key. Its name ends in “.pub”."
        panel.prompt = "Choose"
        panel.showsHiddenFiles = true
        panel.directoryURL = URL.homeDirectory.appending(path: ".ssh")
        // Only the line itself is taken, and never a file that is too large to be one
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count < 20_000 else { return }
        settings.publicKey = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

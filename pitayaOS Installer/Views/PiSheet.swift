import SwiftUI

/// Shows how to connect a Raspberry Pi with a cable, and starts it. It closes by itself when the board's drives are there.
struct PiSheet: View {
    let connection: PiConnection
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let text = Self.text(connection.state)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "cable.connector").font(.system(size: 24)).foregroundStyle(.secondary)
                Text("Install over USB-C").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                        Text(step).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            // As high for one line as for three: nothing jumps while the board comes and goes
            HStack(alignment: .top, spacing: 10) {
                Group {
                    switch connection.state {
                    case .none, .downloading, .sending(0), .starting: ProgressView().controlSize(.small)
                    case .sending(let share): ProgressView(value: share).progressViewStyle(.circular).controlSize(.small)
                    case .ready, .offering: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .trouble: Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    }
                }
                .frame(width: 18, height: 18)
                Text(text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            Text("The app downloads a small Linux system (31 MB) from the Raspberry Pi project and starts your Raspberry Pi with it. Nothing on its drives changes until you click Erase and Install.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { connection.stop(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") { connection.start() }.keyboardShortcut(.defaultAction).disabled(!connection.canStart)
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 460)
        .onChange(of: connection.state) { if connection.state == .offering { dismiss() } }
    }

    static let steps = [
        "Shut down your Raspberry Pi 5 and unplug its power supply.",
        "Hold down its power button while you connect its USB-C port to this Mac. Use a cable that carries data. It also powers the Raspberry Pi.",
        "Release the button when the Raspberry Pi appears below, then click Connect.",
    ]

    static func text(_ state: PiConnection.State) -> String {
        switch state {
        case .none: "Waiting for a Raspberry Pi…"
        case .ready(let chip): "Your Raspberry Pi 5 is ready to connect\(chip.isEmpty ? "" : " (\(chip))"). You can release the button."
        case .downloading: "Downloading the startup software…"
        // The small files take some seconds, and don't count
        case .sending(0): "Connecting to the Raspberry Pi. Don’t unplug the cable."
        case .sending: "Sending the startup software. Don’t unplug the cable."
        case .starting: "Your Raspberry Pi is starting. Its drives appear in about half a minute."
        case .offering: "The drives in your Raspberry Pi are ready."
        case .trouble(let what): what
        }
    }

    /// For the card on the drives page: one short line.
    static func line(_ state: PiConnection.State) -> String {
        switch state {
        case .none: "Connect with a cable…"
        case .ready: "Ready to connect"
        case .downloading, .sending(0): "Connecting…"
        case .sending: "Sending…"
        case .starting: "Starting…"
        case .offering: "Show its drives"
        case .trouble: "Not connected"
        }
    }
}

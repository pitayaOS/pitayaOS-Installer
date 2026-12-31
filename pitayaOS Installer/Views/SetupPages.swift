import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WelcomePage: View {
    let model: InstallerModel
    @State private var showsNotice = false

    /// Always one line, so that nothing moves when the answer comes.
    private var lists: String { model.isAskingForLists ? "Looking for the newest release…" : model.distribution?.about ?? "" }

    var body: some View {
        PageLayout(subtitle: model.distributionProblem.map { "This release can’t be used. \($0)" } ?? "To set up a pitayaOS installer, click Continue.", subtitlePosition: Metrics.welcomeSubtitle) {
            Text(lists).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(lists)
                .frame(maxWidth: Metrics.boxWidth, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 6)
        } footer: {
            // Before anybody buys anything
            Text("You need a Raspberry Pi 5 with an NVMe drive of at least 120 GB. The drive can stay in the Raspberry Pi.").lineLimit(1).minimumScaleFactor(0.91)
        } buttons: {
            // A folder with lists that has gone, or has a mistake, must not lock the user out
            if model.distributionProblem != nil, model.listsFolder != nil { Button("Use Built-in Release") { model.useLists(in: nil); Task { await model.askForLists() } } }
            if model.distributionProblem != nil { Button("Send Feedback…") { model.helpSheet = .feedback } }
            Button("Continue") { if model.needsNotice { showsNotice = true } else { model.goForward() } }
                .disabled(!model.canContinue)
                .buttonStyle(InstallerButtonStyle(isProminent: true))
                .keyboardShortcut(.defaultAction)
        }
        .sheet(isPresented: $showsNotice) { NoticeSheet { model.noticeWasRead(); model.goForward() } }
    }
}

struct ComponentsPage: View {
    let model: InstallerModel
    @State private var rejected: ComponentKind?
    @State private var wanted: ComponentKind?
    @State private var showsVersions = false

    /// Names what is missing: its row may be further down in the list.
    private var subtitle: String {
        let missing = model.missingComponents
        guard model.hasSearched, !missing.isEmpty else { return "These components are needed to build pitayaOS." }
        return "To continue, you need: \(missing.map(\.title).formatted())."
    }

    var body: some View {
        PageLayout(subtitle: subtitle) {
            ScrollBox {
                ForEach(model.needs.kinds) { kind in
                    if kind != model.needs.kinds.first { Divider() }
                    row(kind)
                }
            }
        } footer: {
            if let warning = model.componentWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(1).minimumScaleFactor(0.91).help(warning)
            }
            Spacer(minLength: 8)
            Button("Versions…") { showsVersions = true }.buttonStyle(.link)
        } buttons: {
            NavigationButtons(model: model)
        }
        // On each visit: something may have been installed or deleted since the last one
        .task { await model.findComponents() }
        #if DEBUG
        // To look at a sheet: -InstallerStep components -InstallerGet macOS
        .task { wanted = UserDefaults.standard.string(forKey: "InstallerGet").flatMap { ComponentKind(rawValue: $0) } }
        #endif
        // Other lists may need other things
        .sheet(isPresented: $showsVersions, onDismiss: { Task { await model.findComponents() } }) { VersionsSheet(model: model) }
        .sheet(item: $wanted) { kind in
            if kind == .radioFirmware { RadioFirmwareSheet(model: model) } else { InstallSheet(kind: kind, model: model) }
        }
        .alert("That isn’t the right component.", isPresented: Binding { rejected != nil } set: { if !$0 { rejected = nil } }, presenting: rejected) { _ in
        } message: {
            Text($0.instruction)
        }
    }

    /// What the pop-up button of a component offers: those that were found, and at the end what else can be done.
    private enum Choice: Hashable {
        case component(Component)
        case other, another
    }

    private func row(_ kind: ComponentKind) -> some View {
        ControlRow(title: kind.title, detail: kind == .macOS ? (model.system ?? (model.systems.count == 1 ? model.systems[0] : nil)).map { "Apple’s “Install macOS” app of \($0.version)" } ?? kind.detail : kind.detail) {
            Image(systemName: kind.symbol).font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 30)
        } control: {
            Group {
                if let component = model.selectedComponents[kind] {
                    if kind.isChoosable { popUp(kind, component) } else { Text(component.title).font(.system(size: 13)).foregroundStyle(.secondary) }
                } else if !model.hasSearched {
                    ProgressView().controlSize(.small)
                } else if kind.isChoosable {
                    EqualWidths(spacing: 8) {
                        Button { wanted = kind } label: { Text("Get…").frame(maxWidth: .infinity) }
                        Button { choose(kind) } label: { Text("Choose…").frame(maxWidth: .infinity) }
                    }
                } else {
                    Button("Get…") { wanted = kind }
                }
            }
            .frame(width: Metrics.control, alignment: .trailing)
            status(kind).frame(width: 16)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private func status(_ kind: ComponentKind) -> some View {
        if model.selectedComponents[kind] == nil {
            if model.hasSearched { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Not found") }
        } else if model.hasWarning(kind) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).accessibilityLabel("Needs attention")
        } else {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Found")
        }
    }

    private func popUp(_ kind: ComponentKind, _ component: Component) -> some View {
        Picker(kind.title, selection: Binding { Choice.component(component) } set: { choice in
            switch choice {
            case .component(let component): model.select(component)
            case .other: choose(kind)
            case .another: wanted = kind
            }
        }) {
            ForEach(model.found[kind] ?? []) { Text($0.title).tag(Choice.component($0)) }
            Divider()
            Text("Choose Other…").tag(Choice.other)
            if kind == .macOS || kind == .kernelDebugKit { Text("Get Another Release…").tag(Choice.another) }
        }
        .labelsHidden()
        .buttonSizing(.flexible)
        .help(component.title)
    }

    private func choose(_ kind: ComponentKind) {
        let panel = NSOpenPanel()
        panel.message = kind.instruction
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.directoryURL = model.selectedComponents[kind]?.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { if await !model.choose(url, as: kind) { rejected = kind } }
    }
}

struct BoardPage: View {
    let model: InstallerModel
    @State private var showsLimits = false

    var body: some View {
        PageLayout(subtitle: model.board.map { "pitayaOS will be built for \($0.name)." } ?? "Select the board you want to build pitayaOS for.") {
            CardRow {
                ForEach(model.boards) { board in
                    SelectionCard(title: board.name, lines: [board.status.note], isSelected: model.boardID == board.id, isAvailable: board.isAvailable) {
                        model.boardID = board.id
                    } picture: {
                        BoardPicture(name: board.picture).opacity(board.isAvailable ? 1 : 0.45)
                    }
                }
            }
        } footer: {
            if let board = model.board {
                Button("Known Limitations") { showsLimits = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsLimits) { MissingList(title: "Known Limitations on \(board.name)", note: board.tested.map { "Tested: \($0)" }, missing: board.missing) }
            }
        } buttons: {
            NavigationButtons(model: model)
        }
        // Which options there are depends on the macOS, so it is looked for before the next page
        .task(id: model.boardID) { await model.findComponents() }
    }
}

/// Only if the board can have more than one.
struct MacOSPage: View {
    let model: InstallerModel

    var body: some View {
        PageLayout(subtitle: model.system.map { "The installer will install macOS \($0.version)." } ?? "Select the macOS you want on your \(model.board?.name ?? "board").") {
            CardRow {
                ForEach(model.systems, id: \.build) { system in
                    let isAvailable = model.isAvailable(system)
                    SelectionCard(title: "macOS \(system.version)", lines: model.problem(of: system) ?? [model.status(of: system)?.note ?? ""], isSelected: model.macOSBuild == system.build, isAvailable: isAvailable) {
                        model.select(system)
                    } picture: {
                        MacOSPicture(version: system.version).opacity(isAvailable ? 1 : 0.45)
                    }
                }
            }
        } footer: {
            if model.systems.contains(where: { model.problem(of: $0) != nil }) { Text("To make an installer for macOS 27, this Mac needs macOS 27 or later.").foregroundStyle(.secondary) }
        } buttons: {
            NavigationButtons(model: model)
        }
        // The options come next, and which there are depends on the macOS
        .task(id: model.macOSBuild) { await model.findComponents() }
    }
}

struct OptionsPage: View {
    @Bindable var model: InstallerModel
    @State private var showsSettings = false

    var body: some View {
        PageLayout(subtitle: "Choose the options for \(model.board?.name ?? "the board").") {
            if let board = model.board {
                ScrollBox {
                    ControlRow(title: "Settings for macOS", detail: model.usedSettings.summary) {
                    } control: {
                        Button { showsSettings = true } label: { Text("Change…").frame(maxWidth: .infinity) }.frame(width: Metrics.control)
                    }
                    ForEach(board.options) { option in
                        Divider()
                        OptionRow(option: option, board: board, values: $model.optionValues)
                    }
                }
            }
        } buttons: {
            NavigationButtons(model: model)
        }
        .sheet(isPresented: $showsSettings) { FirstSettingsSheet(model: model) }
    }
}

/// One option, with the control for its kind.
struct OptionRow: View {
    let option: BoardOption
    let board: Board
    @Binding var values: OptionValues

    var body: some View {
        let value = option.value(in: values, of: board)
        let conflict = option.conflictReason(in: values, of: board)
        let problem = option.problem(with: value)
        ControlRow(title: option.title, detail: problem ?? conflict ?? option.detail(for: value), isProblem: problem != nil) {
        } control: {
            control(value).labelsHidden().disabled(conflict != nil || !option.isAvailable).frame(width: Metrics.control, alignment: .trailing)
        }
    }

    @ViewBuilder private func control(_ value: OptionValue) -> some View {
        switch option.kind {
        case .toggle:
            Toggle(option.title, isOn: Binding { value == .toggle(true) } set: { values[option.id] = .toggle($0) })
                .toggleStyle(.switch)
        case .choice(let choices, _):
            Picker(option.title, selection: Binding { value } set: { values[option.id] = $0 }) {
                ForEach(choices) { Text($0.title).tag(OptionValue.choice($0.id)).selectionDisabled(!$0.isAvailable) }
            }
            .buttonSizing(.flexible)
        case .hex(_, let placeholder):
            TextField(option.title, text: Binding { if case .text(let text) = value { text } else { "" } } set: { values[option.id] = .text($0) },
                      prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13).monospacedDigit())
                .autocorrectionDisabled()
        }
    }
}

private struct BoardPicture: View {
    let name: String?

    var body: some View {
        if let name, let image = NSImage(named: name) {
            Image(nsImage: image).resizable().scaledToFit().scaleEffect(1.6)
        } else {
            Image(systemName: "cpu").font(.system(size: 48)).foregroundStyle(.secondary)
        }
    }
}

extension TestStatus {
    /// For the user.
    var note: String {
        switch self {
        case .tested: "Tested"
        case .experimental: "Experimental"
        case .untested: "Not tested yet"
        case .planned: "Planned"
        }
    }
}

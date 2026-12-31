import AppKit
import SwiftUI

/// Which version of each project is built, and where the lists come from.
struct VersionsSheet: View {
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss
    @State private var editing: String?
    @State private var version = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Versions").font(.system(size: 15, weight: .bold)).accessibilityAddTraits(.isHeader)
            HStack {
                Text("Lists:")
                Picker("Lists", selection: Binding { Lists.current } set: { choice in
                    switch choice {
                    case .current: break
                    case .app: model.useLists(in: nil)
                    case .published: model.usePublishedLists()
                    case .folder: if let folder = chooseFolder("Choose the folder with release.json.") { model.useLists(in: folder) }
                    }
                }) {
                    Text(current).tag(Lists.current)
                    if let published = model.published, model.distribution?.origin != published.origin { Text(published.place).tag(Lists.published) }
                    if model.distribution.map({ if case .app = $0.origin { false } else { true } }) ?? true { Text("From the app").tag(Lists.app) }
                    Divider()
                    Text("Folder on This Mac…").tag(Lists.folder)
                }
                .labelsHidden()
                .buttonSizing(.flexible)
                .frame(width: Self.control)
                Spacer()
                if let distribution = model.distribution { Text("pitayaOS \(distribution.title)").foregroundStyle(.secondary).help(distribution.about) }
            }
            if let problem = model.distributionProblem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.needs.projects) { project in
                        if project != model.needs.projects.first { Divider() }
                        row(project)
                    }
                }
                .padding(.horizontal, 12)
            }
            .frame(height: 260)
            .background(Color.installerBox)
            .border(Color.installerBoxBorder)
            Text(problem ?? "Only the release’s own versions have been tested together.")
                .font(.system(size: 11)).foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            HStack {
                Button("Use Release for All") { for project in model.needs.projects { model.setSource(model.distribution?.localFolders[project.name] == nil ? nil : .release, of: project.name) } }
                Spacer()
                Button("Done") { if !version.isEmpty, let project = model.needs.projects.first(where: { $0.name == editing }) { accept(project) }; dismiss() }.keyboardShortcut(.defaultAction).disabled(editing != nil && !version.isEmpty && !ProjectSource.isVersion(version))
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 520)
    }

    private func row(_ project: MacOSFile.Project) -> some View {
        let source = model.source(of: project)
        return HStack {
            Text(project.name).font(.system(size: 13, weight: .medium))
            Spacer()
            if editing == project.name {
                HStack(spacing: 8) {
                    TextField("Version", text: $version, prompt: Text("Commit, branch or tag"))
                        .textFieldStyle(.roundedBorder).labelsHidden().autocorrectionDisabled()
                        .onSubmit { accept(project) }
                        .onExitCommand { editing = nil; version = "" }
                    Button("Use") { accept(project) }.disabled(!ProjectSource.isVersion(version))
                }
                .frame(width: Self.control)
            } else {
                Picker(project.name, selection: Binding { Choice.source(source) } set: { choice in
                    switch choice {
                    case .source(let source): set(source, project)
                    case .version: version = ""; editing = project.name
                    case .folder: chooseSources(project)
                    }
                }) {
                    Text(ProjectSource.release.title(for: project) + (project.commit == nil ? "" : " (release)")).tag(Choice.source(.release))
                    if source != .release { Text(source.title(for: project)).tag(Choice.source(source)) }
                    Divider()
                    if project.url != nil { Text("Other Version…").tag(Choice.version) }
                    Text("Folder on This Mac…").tag(Choice.folder)
                }
                .labelsHidden()
                .buttonSizing(.flexible)
                .frame(width: Self.control)
                .help(source.path ?? source.title(for: project))
            }
        }
        .frame(height: 38)
    }

    private static let control: CGFloat = 260

    private var current: String {
        if let folder = model.listsFolder { return folder.path.abbreviatingHome }
        return model.distribution.flatMap { $0.origin.published == nil ? nil : $0.place } ?? "From the app"
    }

    private enum Lists: Hashable { case current, app, published, folder }

    private enum Choice: Hashable {
        case source(ProjectSource)
        case version, folder
    }

    private func chooseSources(_ project: MacOSFile.Project) {
        guard let folder = chooseFolder("Choose the folder with the sources of \(project.name), or with its built parts.") else { return }
        let manager = FileManager.default, parts = (project.products ?? [:]).values.map { ($0 as NSString).lastPathComponent }
        if !parts.isEmpty, parts.contains(where: { manager.fileExists(atPath: folder.appending(path: $0).path) }) {
            set(.built(folder.path), project)
        } else if manager.fileExists(atPath: folder.appending(path: ".git").path) || project.maker != nil {
            set(.folder(folder.path), project)
        } else {
            problem = "“\(folder.lastPathComponent)” has neither a git repository nor built parts of \(project.name)."
        }
    }

    private func accept(_ project: MacOSFile.Project) {
        guard ProjectSource.isVersion(version) else { return }
        set(.version(version), project)
        editing = nil
    }

    private func set(_ source: ProjectSource, _ project: MacOSFile.Project) {
        problem = nil
        // Without an entry the lists decide, and they may name a folder
        model.setSource(source == .release && model.distribution?.localFolders[project.name] == nil ? nil : source, of: project.name)
    }

    private func chooseFolder(_ message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

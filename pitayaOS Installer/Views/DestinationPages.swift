import AppKit
import SwiftUI

struct DestinationPage: View {
    let model: InstallerModel
    @State private var showsPi = false
    @State private var hasWaited = false

    private var subtitle: String {
        if let drive = model.selectedDrive, drive.isInBoard { return "macOS will be installed on the \(drive.nameInText)." }
        if let drive = model.selectedDrive { return "The pitayaOS installer will be written to the drive “\(drive.name)”." }
        if model.destination == .images { return "A disk image will be created, to write to a drive later." }
        if model.offersPiDrives {
            if model.offeredDrives.isEmpty { return hasWaited ? "No drive was found in your Raspberry Pi. Check the SSD, then connect again." : "Waiting for the drives of your Raspberry Pi…" }
            return model.offeredDrives.contains { model.problem(of: $0) == nil } ? "On which drive of your Raspberry Pi should macOS be installed?" : "None of the drives in your Raspberry Pi can be used."
        }
        return "Where should the pitayaOS installer be written?"
    }

    var body: some View {
        PageLayout(subtitle: subtitle) {
            CardRow {
                // The three ways are always there, in the same order: the board itself, a drive on this Mac, and an image
                if !model.offersPiDrives {
                    SelectionCard(title: "Raspberry Pi over USB-C", lines: ["Its drive stays in it", PiSheet.line(model.pi.state)], isSelected: false) {
                        if model.pi.state == .offering { model.showsAllDrives = false } else { showsPi = true }
                    } picture: {
                        PiPicture()
                    }
                }
                ForEach(model.offeredDrives) { drive in
                    SelectionCard(title: drive.name, lines: ["\(drive.size.sizeText) total", model.problem(of: drive)?.text ?? drive.contentsLine],
                                  isSelected: model.selectedDrive == drive, isAvailable: model.problem(of: drive) == nil) {
                        model.destination = .drive(drive.id)
                    } picture: {
                        DrivePicture(drive: drive)
                    }
                }
                if !model.offersPiDrives {
                    if model.offeredDrives.isEmpty {
                        SelectionCard(title: "Drive on This Mac", lines: ["With a USB adapter", "None is connected"], isSelected: false, isAvailable: false) {} picture: {
                            Image(systemName: "externaldrive").resizable().scaledToFit().foregroundStyle(.tertiary).padding(16)
                        }
                    }
                    SelectionCard(title: "Disk Image", lines: ["To write to a drive", "yourself later"], isSelected: model.destination == .images) {
                        model.destination = .images
                    } picture: {
                        DiskImagePicture()
                    }
                }
            }
        } footer: {
            Group {
                if model.offersPiDrives { Button("Show All Drives") { model.showsAllDrives = true }.buttonStyle(.link) }
                // A new drive has no partitions: macOS asks, and “Initialize” would only cost time
                else { Text("If macOS says it can’t read a new drive, click Ignore.").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity)
        } buttons: {
            NavigationButtons(model: model)
        }
        .onChange(of: model.offersPiDrives) { model.offerChanged() }
        .task(id: model.offersPiDrives && model.offeredDrives.isEmpty) {
            hasWaited = false
            guard model.offersPiDrives, model.offeredDrives.isEmpty else { return }
            try? await Task.sleep(for: .seconds(25))
            if !Task.isCancelled { hasWaited = true }
        }
        .sheet(isPresented: $showsPi) { PiSheet(connection: model.pi) }
    }
}

struct ImageSettingsPage: View {
    @Bindable var model: InstallerModel

    var body: some View {
        PageLayout(subtitle: "Choose the size of the drive that the disk image is for.") {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                row("Drive size:") {
                    Picker("Drive size", selection: $model.images.size) {
                        ForEach(ImageSettings.standardSizes, id: \.self) {
                            Text($0 % 1000 == 0 ? "\($0 / 1000) TB" : "\($0.formatted(.number.grouping(.never))) GB").tag(ImageSettings.Size.standard($0))
                        }
                        Divider()
                        Text("Other").tag(ImageSettings.Size.custom)
                    }
                    .buttonSizing(.flexible)
                }
                // Always there, to be compared with the real drive. Only for another size it can be changed
                row("Exact size:") {
                    TextField("Bytes", text: isCustom ? $model.images.customBytes : .constant(model.images.bytes?.formatted() ?? ""), prompt: Text("Size in bytes"))
                        .textFieldStyle(.roundedBorder)
                        .disabled(!isCustom)
                }
                row("Sector size:") {
                    Picker("Sector size", selection: $model.images.sectorSize) {
                        ForEach(ImageSettings.sectorSizes, id: \.self) { Text("\($0.formatted(.number.grouping(.never))) bytes").tag($0) }
                    }
                    .buttonSizing(.flexible)
                }
                row("Save in:") {
                    HStack(spacing: 8) {
                        Text(model.images.folder.lastPathComponent).lineLimit(1).truncationMode(.middle).help(model.images.folder.path(percentEncoded: false))
                        Spacer(minLength: 0)
                        Button("Choose…", action: chooseFolder)
                    }
                }
            }
            .labelsHidden()
            .font(.system(size: 13))
            .buttonStyle(.bordered)
        } footer: {
            Group {
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor) }
                else { Text("The disk image fits only a drive of exactly this size.").foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.91).frame(maxWidth: .infinity)
        } buttons: {
            NavigationButtons(model: model)
        }
    }

    private var isCustom: Bool { model.images.size == .custom }

    private func row(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        GridRow {
            Text(title).gridColumnAlignment(.trailing)
            control().frame(width: 240)
        }
    }

    private var problem: String? {
        model.images.problem(minimum: model.minimumDriveSize) ?? (model.images.folderExists ? nil : "The folder “\(model.images.folder.lastPathComponent)” can’t be found. Choose another one.")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = model.images.folder
        if panel.runModal() == .OK, let url = panel.url { model.images.folder = url }
    }
}

extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}

import SwiftUI
import UniformTypeIdentifiers

/// The round picture above the title.
struct HeroPicture: View {
    var body: some View {
        Image(.hero).resizable().interpolation(.high).accessibilityHidden(true)
    }
}

/// The grey circle of the last page.
struct StatusPicture: View {
    let symbol: String

    var body: some View {
        Circle()
            .fill(Color.installerStatus)
            .overlay(Image(systemName: symbol).font(.system(size: 68, weight: .medium)).foregroundStyle(.white))
            .accessibilityHidden(true)
    }
}

/// The number of a macOS. Apple's own pictures of it aren't ours to pass on.
struct MacOSPicture: View {
    let version: String

    private var colors: [Color] { version.majorVersion == "26" ? [.init(red: 0.95, green: 0.55, blue: 0.66), .init(red: 0.76, green: 0.20, blue: 0.40)] : [.init(red: 0.56, green: 0.30, blue: 0.58), .init(red: 0.25, green: 0.08, blue: 0.30)] }

    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
            .overlay(Text(version.majorVersion).font(.system(size: 38, weight: .semibold, design: .rounded)).foregroundStyle(.white))
            .frame(width: 78, height: 78)
    }
}

struct DrivePicture: View {
    let drive: Drive

    var body: some View {
        if let kind = drive.inBoard {
            PiPicture(symbol: kind.symbol)
        } else if let image = drive.icon.flatMap(NSImage.init(contentsOf:)) {
            Image(nsImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: "externaldrive.fill").resizable().scaledToFit().foregroundStyle(.secondary).padding(12)
        }
    }
}

struct PiPicture: View {
    var symbol = "cable.connector"

    var body: some View {
        Image("pi5").resizable().scaledToFit().scaleEffect(1.25)
            .overlay(alignment: .bottomTrailing) { Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary) }
    }
}

struct DiskImagePicture: View {
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: "dmg") ?? .diskImage)).resizable().scaledToFit()
    }
}

struct DestinationPicture: View {
    let destination: BuildPlan.Destination

    var body: some View {
        VStack(spacing: 3) {
            Group {
                switch destination {
                case .drive(let drive): DrivePicture(drive: drive)
                case .images: DiskImagePicture()
                }
            }
            .frame(width: 84, height: 84)
            Text(destination.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// In place of the destination, for a build that has none.
struct PartsPicture: View {
    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: "shippingbox.fill").resizable().scaledToFit().foregroundStyle(.brown).padding(10).frame(width: 84, height: 84)
            Text("Kernel and drivers").font(.system(size: 13))
        }
    }
}

extension BuildPlan.Destination {
    var name: String {
        switch self {
        case .drive(let drive): drive.name
        case .images(let settings): settings.folder.lastPathComponent
        }
    }
}

extension Int64 {
    /// As the Finder writes it.
    var sizeText: String { formatted(.byteCount(style: .file)) }
}

import DiskArbitration
import Foundation
import IOKit
import IOKit.kext
import IOKit.storage
import Observation

/// The drives that could become an installer, kept up to date. It only looks: nothing here writes, mounts or ejects. The drives in a Raspberry Pi stay closed while the app runs: macOS would open them by itself, and writable.
@Observable
final class DriveMonitor {
    private(set) var drives: [Drive] = []

    @ObservationIgnored private var session: DASession?
    @ObservationIgnored private var disks: [String: DADisk] = [:]
    @ObservationIgnored private var update: Task<Void, Never>?
    @ObservationIgnored private var closed: MountGuard?

    /// The monitor has to live as long as the app: Disk Arbitration keeps a plain pointer to it.
    func start() {
        guard session == nil, let session = DASessionCreate(kCFAllocatorDefault) else { return }
        self.session = session
        closed = MountGuard(reason: "pitayaOS Installer keeps the drives in a Raspberry Pi closed.") { DriveMonitor.isInBoard($0) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { disk, me in DriveMonitor.with(me) { $0.appeared(disk) } }, me)
        DARegisterDiskDisappearedCallback(session, nil, { disk, me in DriveMonitor.with(me) { $0.disappeared(disk) } }, me)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { disk, _, me in DriveMonitor.with(me) { $0.appeared(disk) } }, me)
        DASessionSetDispatchQueue(session, .main)
    }

    private nonisolated static func with(_ context: UnsafeMutableRawPointer?, _ body: @MainActor (DriveMonitor) -> Void) {
        guard let context else { return }
        let monitor = Unmanaged<DriveMonitor>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { body(monitor) }
    }

    private func appeared(_ disk: DADisk) {
        guard let name = Self.bsdName(disk) else { return }
        disks[name] = disk
        scheduleUpdate()
    }

    private func disappeared(_ disk: DADisk) {
        guard let name = Self.bsdName(disk) else { return }
        disks[name] = nil
        // Without waiting: a drive that is gone must not stay selected
        drives.removeAll { $0.bsdName == name }
        scheduleUpdate()
    }

    #if DEBUG
    /// For tests: drives that aren't there.
    func pretend(_ drives: [Drive]) { self.drives = drives }
    #endif

    /// One drive arrives as many disks and volumes.
    private func scheduleUpdate() {
        update?.cancel()
        update = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { drives = readDrives() }
        }
    }

    private func readDrives() -> [Drive] {
        let descriptions = disks.compactMapValues { DADiskCopyDescription($0) as? [CFString: Any] }
        let startup = Self.startupDisks()

        // APFS shows a drive's volumes on a disk of their own, so the way back is through the registry
        var volumes: [String: [Drive.Volume]] = [:], linux = Set<String>()
        for name in descriptions.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard let volume = descriptions[name]?[kDADiskDescriptionVolumeNameKey] as? String, let disk = disks[name] else { continue }
            let media = DADiskCopyIOMedia(disk)
            defer { IOObjectRelease(media) }
            let roles = IORegistryEntryCreateCFProperty(media, "Role" as CFString, nil, 0)?.takeRetainedValue() as? [String] ?? [], content = descriptions[name]?[kDADiskDescriptionMediaContentKey] as? String
            let own = Drive.Volume(name: volume, roles: Set(roles), group: IORegistryEntryCreateCFProperty(media, "VolGroupUUID" as CFString, nil, 0)?.takeRetainedValue() as? String ?? "", isEFI: content?.uppercased() == DriveLayout.Kind.firmware.uuidString)
            for whole in Self.wholeDisks(above: media) { volumes[whole, default: []].append(own) }
        }

        var unknown = Set<String>(), parted = Set<String>()
        for (name, info) in descriptions {
            if info[kDADiskDescriptionMediaWholeKey] as? Bool == false, let disk = disks[name] {
                let media = DADiskCopyIOMedia(disk); defer { IOObjectRelease(media) }
                parted.formUnion(Self.wholeDisks(above: media))
            }
            let content = info[kDADiskDescriptionMediaContentKey] as? String, isLinux = Drive.isLinux(content), isUnknown = Drive.isUnknown(content, kind: info[kDADiskDescriptionVolumeKindKey] as? String)
            guard isLinux || isUnknown, let disk = disks[name] else { continue }
            let media = DADiskCopyIOMedia(disk); defer { IOObjectRelease(media) }
            if isLinux { linux.formUnion(Self.wholeDisks(above: media)) } else { unknown.formUnion(Self.wholeDisks(above: media)) }
        }

        // More than one SSD in a board: each gets the number that Linux has given it
        let ssds = descriptions.filter { name, info in Drive.isOffered(Self.summary(info)) && Drive.BoardKind(maker: info[kDADiskDescriptionDeviceVendorKey] as? String ?? "") == .ssd && disks[name].map { disk in let media = DADiskCopyIOMedia(disk); defer { IOObjectRelease(media) }; return Self.isInBoard(media) } == true }
            .sorted { ($0.value[kDADiskDescriptionDeviceVendorKey] as? String ?? "", $0.key) < ($1.value[kDADiskDescriptionDeviceVendorKey] as? String ?? "", $1.key) }.map(\.key)
        return descriptions.compactMap { name, info -> Drive? in
            guard let disk = disks[name], Drive.isOffered(Self.summary(info)), let size = info[kDADiskDescriptionMediaSizeKey] as? Int64, size > 0 else { return nil }
            let media = DADiskCopyIOMedia(disk)
            defer { IOObjectRelease(media) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS else { return nil }
            let maker = (info[kDADiskDescriptionDeviceVendorKey] as? String ?? "").trimmingCharacters(in: .whitespaces), inBoard = Self.isInBoard(media) ? Drive.BoardKind(maker: maker) : nil
            let model = [kDADiskDescriptionDeviceVendorKey, kDADiskDescriptionDeviceModelKey]
                .compactMap { (info[$0] as? String)?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            let shown = Drive.shown(volumes[name] ?? [])
            return Drive(
                id: id, bsdName: name, name: inBoard?.name(ssds.count > 1 ? ssds.firstIndex(of: name).map { $0 + 1 } : nil) ?? (model.isEmpty ? "External Drive" : model), size: size, blockSize: info[kDADiskDescriptionMediaBlockSizeKey] as? Int ?? 512,
                problem: Drive.problem(isWritable: info[kDADiskDescriptionMediaWritableKey] as? Bool ?? false, isStartupDisk: startup.contains(name), inBoard: inBoard),
                icon: Self.icon(info), volumes: shown.volumes, hasLinux: linux.contains(name), hasUnknown: unknown.contains(name), hasPartitions: parted.contains(name) || !shown.volumes.isEmpty, macOS: shown.macOS, inBoard: inBoard, nameInBoard: inBoard == nil ? nil : maker)
        }
        .sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }

    /// Whether this very drive is still there, and still one that may be erased. Asked right before anything is written: the list on the screen may be a moment old.
    static func isUnchanged(_ drive: Drive) -> Bool {
        guard drive.problem == nil, let session = DASessionCreate(kCFAllocatorDefault), let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, drive.bsdName),
              let info = DADiskCopyDescription(disk) as? [CFString: Any], Drive.isOffered(summary(info)), info[kDADiskDescriptionMediaSizeKey] as? Int64 == drive.size,
              info[kDADiskDescriptionMediaBlockSizeKey] as? Int == drive.blockSize, info[kDADiskDescriptionMediaWritableKey] as? Bool == true, !startupDisks().contains(drive.bsdName) else { return false }
        let media = DADiskCopyIOMedia(disk); defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS && id == drive.id
    }

    private static func summary(_ info: [CFString: Any]) -> Drive.Description {
        Drive.Description(isWhole: info[kDADiskDescriptionMediaWholeKey] as? Bool, isInternal: info[kDADiskDescriptionDeviceInternalKey] as? Bool,
                          bus: info[kDADiskDescriptionDeviceProtocolKey] as? String, content: info[kDADiskDescriptionMediaContentKey] as? String)
    }

    private static func bsdName(_ disk: DADisk) -> String? {
        DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    /// Whether this disk, or a volume on it, comes from a Raspberry Pi on this Mac's port. The nearest USB device above it counts, not a hub in between.
    nonisolated static func isInBoard(_ media: io_object_t) -> Bool {
        func number(_ key: String) -> Int? { IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, nil, IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? Int }
        return number("idVendor") == Drive.boardVendor && number("idProduct") == Drive.boardProduct
    }

    /// The disks that this Mac runs from, with the user's folder and this app.
    private static func startupDisks() -> Set<String> {
        ["/", NSHomeDirectory(), Bundle.main.bundlePath].reduce(into: []) { $0.formUnion(wholeDisks(holding: $1)) }
    }

    /// The BSD names of the whole disks on which this file lies.
    static func wholeDisks(holding path: String) -> Set<String> {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return [] }
        let device = withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard device.hasPrefix("/dev/"), let matching = IOBSDNameMatching(kIOMainPortDefault, 0, (device as NSString).lastPathComponent) else { return [] }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return [] }
        defer { IOObjectRelease(media) }
        return wholeDisks(above: media)
    }

    /// The BSD names of the whole disks that this one lies on, itself included.
    nonisolated static func wholeDisks(above media: io_object_t) -> Set<String> {
        var names = Set<String>(), iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        func add(_ entry: io_object_t) {
            guard IOObjectConformsTo(entry, kIOMediaClass) != 0,
                  IORegistryEntryCreateCFProperty(entry, kIOMediaWholeKey as CFString, nil, 0)?.takeRetainedValue() as? Bool == true,
                  let name = IORegistryEntryCreateCFProperty(entry, kIOBSDNameKey as CFString, nil, 0)?.takeRetainedValue() as? String else { return }
            names.insert(name)
        }
        add(media)
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            add(entry)
            IOObjectRelease(entry)
        }
        return names
    }

    private static func icon(_ info: [CFString: Any]) -> URL? {
        guard let icon = info[kDADiskDescriptionMediaIconKey] as? [String: Any], let bundle = icon["CFBundleIdentifier"] as? String,
              let file = icon["IOBundleResourceFile"] as? String,
              let kext = KextManagerCreateURLForBundleIdentifier(kCFAllocatorDefault, bundle as CFString)?.takeRetainedValue() as URL? else { return nil }
        let url = kext.appending(path: "Contents/Resources/\(file)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

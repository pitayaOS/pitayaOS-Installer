import DiskArbitration
import Foundation
import IOKit

/// Says no to everybody who wants to open a volume of certain drives, macOS included. Volumes of APFS lie on a disk of their own, so the way back is looked up each time.
nonisolated final class MountGuard: @unchecked Sendable {
    private final class Box: Sendable {
        let reason: String, isClosed: @Sendable (io_object_t) -> Bool
        init(_ reason: String, _ isClosed: @escaping @Sendable (io_object_t) -> Bool) { (self.reason, self.isClosed) = (reason, isClosed) }
    }
    private let session: DASession?
    private let queue = DispatchQueue(label: "io.xcr.pitayaOS-Installer.mounts")
    private let box: Unmanaged<Box>
    private static let callback: DADiskMountApprovalCallback = { disk, context in
        guard let context else { return nil }
        let media = DADiskCopyIOMedia(disk); defer { IOObjectRelease(media) }
        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
        guard box.isClosed(media) else { return nil }
        return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnExclusiveAccess), box.reason as CFString))
    }

    init(reason: String, isClosed: @escaping @Sendable (io_object_t) -> Bool) {
        // Kept for good: a last question may come while the session ends
        box = Unmanaged.passRetained(Box(reason, isClosed))
        session = DASessionCreate(kCFAllocatorDefault)
        guard let session else { return }
        DARegisterDiskMountApprovalCallback(session, nil, Self.callback, box.toOpaque())
        DASessionSetDispatchQueue(session, queue)
    }

    /// Without taking back the question itself, macOS would go on asking, and everybody who opens a volume would wait for an answer that never comes.
    func end() {
        queue.sync {
            guard let session else { return }
            DAUnregisterCallback(session, unsafeBitCast(Self.callback, to: UnsafeMutableRawPointer.self), box.toOpaque())
            DASessionSetDispatchQueue(session, nil)
        }
    }
    deinit { end() }
}

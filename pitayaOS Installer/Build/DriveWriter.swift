import DiskArbitration
import Foundation
import Security

/// A drive that belongs to the app for a while: its volumes are closed, nobody can open them again, and it is open for writing.
/// It is taken before the build begins, so that macOS asks for the password while somebody is there. Nothing on it changes before `write`.
nonisolated final class DriveHold: Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    let drive: Drive
    private let device: RawDevice
    private let mounts: MountGuard
    private let tools: DiskTools
    /// Whether it is still the drive that was chosen, and one that may be written to. Asked again right before the first byte.
    private let isStill: @Sendable (Drive) async -> Bool

    private init(drive: Drive, device: RawDevice, mounts: MountGuard, tools: DiskTools, isStill: @escaping @Sendable (Drive) async -> Bool) {
        (self.drive, self.device, self.mounts, self.tools, self.isStill) = (drive, device, mounts, tools, isStill)
    }

    /// - Parameter isStill: only tests give another one, for disk images.
    static func take(_ drive: Drive, tools: DiskTools, isStill: @escaping @Sendable (Drive) async -> Bool = { drive in await MainActor.run { DriveMonitor.isUnchanged(drive) } }) async throws -> DriveHold {
        let gone = Failure(errorDescription: "“\(drive.name)” isn’t connected any more, or it is another drive now. Nothing was changed.")
        guard await isStill(drive) else { throw gone }
        let mounts = MountGuard(reason: "pitayaOS Installer is writing to this drive.") { [held = drive.bsdName] in DriveMonitor.wholeDisks(above: $0).contains(held) }
        do {
            try await tools.run(["/usr/sbin/diskutil", "unmountDisk", "/dev/\(drive.bsdName)"], tries: 3, or: "“\(drive.name)” is in use by another program. Close all files on it, then try again.")
            let device = try await RawDevice.open("/dev/r\(drive.bsdName)", drive: drive)
            guard await isStill(drive) else { throw gone }
            return DriveHold(drive: drive, device: device, mounts: mounts, tools: tools, isStill: isStill)
        } catch {
            mounts.end()
            // Not in the cancelled task: the user's volumes come back in every case
            await Task.detached { try? await tools.run(["/usr/sbin/diskutil", "mountDisk", "/dev/\(drive.bsdName)"], or: "") }.value
            throw error
        }
    }

    /// Everything on the drive is lost from here on. If it ends early, the first MiB is empty: no board starts from it, and no Mac takes it for something that it isn't.
    /// - Parameters:
    ///   - begin: called right before the first byte. An error before that has changed nothing.
    ///   - reader: reads the drive back in place of this Mac. Nil, or if it fails: this Mac does it.
    ///   - skip: asked while the drive is read back. With yes that ends, and the rest goes on.
    ///   - progress: the share of the whole, 0 to 1. The second half is reading back.
    /// - Returns: whether all of it was read back and compared.
    @discardableResult @concurrent func write(_ image: DriveImage, begin: @Sendable () -> Void = {}, reader: (any DriveReader)? = nil, skip: @escaping @Sendable () -> Bool = { false }, progress: @Sendable (Double) -> Void) async throws -> Bool {
        let manifest = image.manifest, file = try DriveFile(image.url)
        guard image.size == drive.size, manifest.size == drive.size, file.size == drive.size, manifest.sector == drive.blockSize, let first = manifest.stretches.first, first.offset == 0 else {
            throw Failure(errorDescription: "The installer was made for a drive of another size. Nothing was changed.")
        }
        guard await isStill(drive) else { throw Failure(errorDescription: "“\(drive.name)” isn’t connected any more, or it is another drive now. Nothing was changed.") }
        let rest = Array(manifest.stretches.dropFirst()), total = Double(2 * rest.map(\.count).reduce(0, +))
        var done: Int64 = 0
        func step(_ count: Int) throws {
            try Task.checkCancellation()
            done += Int64(count)
            progress(Double(done) / total)
        }
        let clock = ContinuousClock(), start = clock.now
        /// How quick the drive is, for the log.
        func note(_ what: String, since: ContinuousClock.Instant) {
            let seconds = Double((clock.now - since).components.seconds) + 0.001, bytes = Double(done)
            tools.note("\(what): \(done.formatted()) bytes after \(Int(seconds)) s, \(String(format: "%.1f", bytes / seconds / 1e6)) MB/s")
        }
        // Without the old table nothing on the drive counts, whatever happens now
        begin()
        try device.write(count: first.count, at: 0) { _, _ in }
        try device.finish()
        for stretch in rest {
            try device.write(count: stretch.count, at: stretch.offset) { part, offset in if !stretch.isZero { try file.read(into: part, at: offset) } } done: { try step($0) }
        }
        try device.finish()
        note("Written to \(drive.bsdName)", since: start)
        let reading = clock.now, written = done
        // From here on it reads: also for a drive so small that nothing else says so
        progress(0.5)
        var isVerified = true, isRead = false
        do {
            if let reader {
                do {
                    try await self.read(rest, by: reader, skip: skip) { try step($0) }
                    isRead = true
                } catch let error where !(error is Failure) && !(error is Skipped) && !(error is CancellationError) {
                    try Task.checkCancellation()
                    tools.note("The Raspberry Pi couldn’t read its drive itself: \(error.localizedDescription) It is read over the cable")
                    done = written
                }
            }
            for stretch in rest where !isRead {
                try compare(stretch) {
                    if skip() { throw Skipped() }
                    try step($0)
                }
            }
        } catch is Skipped { isVerified = false }
        done -= written
        note(isVerified ? "Read back \(isRead ? "by the Raspberry Pi" : "from \(drive.bsdName)")" : "NOT VERIFIED, as the user wanted. Read back from \(drive.bsdName)", since: reading)
        // Not to be cut off between these
        try device.write(count: first.count, at: 0) { part, offset in try file.read(into: part, at: offset) }
        try device.finish()
        try compare(first) { _ in }
        progress(1)
        return isVerified
    }

    private struct Skipped: Error {}

    private func compare(_ stretch: DriveManifest.Stretch, done: (Int) throws -> Void) throws {
        try compare(stretch, with: try device.checksum(count: stretch.count, at: stretch.offset, done: done))
    }

    private func compare(_ stretch: DriveManifest.Stretch, with checksum: Data) throws {
        guard checksum != stretch.checksum else { return }
        tools.note("DIFFERENT from the image: \(stretch.count) bytes at \(stretch.offset)")
        throw Failure(errorDescription: "The \(drive.nameInText) doesn’t give back what was written to it. The drive or its cable may be damaged.")
    }

    /// The board says each checksum when it has it, up to four at once.
    private func read(_ stretches: [DriveManifest.Stretch], by reader: any DriveReader, skip: @escaping @Sendable () -> Bool, done: (Int) throws -> Void) async throws {
        let (found, continuation) = AsyncThrowingStream.makeStream(of: Int.self)
        async let reading: Void = {
            do {
                try await reader.checksums(of: stretches) { index, checksum in
                    try compare(stretches[index], with: checksum)
                    if skip() { throw Skipped() }
                    continuation.yield(index)
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }()
        // One stretch may take the board half a minute: nobody who skips should wait for it
        let watcher = Task { while !Task.isCancelled { if skip() { return continuation.finish(throwing: Skipped()) }; try? await Task.sleep(for: .milliseconds(200)) } }
        defer { watcher.cancel() }
        for try await index in found { try done(Int(stretches[index].count)) }
        await reading
    }

    /// Fails if the drive isn't there any more.
    func check() async throws { guard await isStill(drive) else { throw Failure(errorDescription: "“\(drive.name)” isn’t connected any more. Nothing was changed on it. Connect it again, then start anew.") } }

    /// Has to come at the end in every case. A finished drive is ejected; one that wasn't touched is given back as it was.
    func release(_ end: End) async {
        device.close()
        // While it is ejected nobody may open its volumes; then they are the user's again
        if end != .finished { mounts.end() }
        defer { if end == .finished { mounts.end() } }
        let tools = tools, disk = "/dev/\(drive.bsdName)"
        await Task.detached {
            switch end {
            case .finished: try? await tools.run(["/usr/sbin/diskutil", "eject", disk], tries: 3, or: "")
            case .untouched: try? await tools.run(["/usr/sbin/diskutil", "mountDisk", disk], or: "")
            case .incomplete: break
            }
        }.value
    }

    enum End: Sendable { case finished, untouched, incomplete }
}

/// A whole drive as one row of bytes, past macOS's memory for files: what is read comes from the drive itself.
nonisolated final class RawDevice: @unchecked Sendable {
    private let name: String
    private let lock = NSLock()
    private var descriptor: Int32

    /// As it goes to the drive and back. A raw device wants whole sectors.
    private static let step = 4 << 20

    private init(_ descriptor: Int32, name: String) { (self.descriptor, self.name) = (descriptor, name) }
    deinit { close() }

    func close() { lock.withLock { if descriptor >= 0 { Darwin.close(descriptor) }; descriptor = -1 } }

    /// macOS asks the user for permission if the drive doesn't belong to them, and real ones never do.
    @concurrent static func open(_ path: String, drive: Drive) async throws -> RawDevice {
        var descriptor = Darwin.open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == EACCES || errno == EPERM { descriptor = try Permission.open(path, for: "pitayaOS Installer wants to erase “\(drive.name)” and write the installer to it.") }
        guard descriptor >= 0 else { throw DriveHold.Failure(errorDescription: "“\(drive.name)” couldn’t be opened: \(String(cString: strerror(errno))). Nothing was changed.") }
        let device = RawDevice(descriptor, name: drive.name)
        // sys/disk.h: DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT
        var info = stat(), sector: UInt32 = 0, count: UInt64 = 0
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFCHR, ioctl(descriptor, 0x4004_6418, &sector) == 0, ioctl(descriptor, 0x4008_6419, &count) == 0,
              Int(sector) == drive.blockSize, count.multipliedReportingOverflow(by: UInt64(sector)) == (UInt64(drive.size), false) else {
            throw DriveHold.Failure(errorDescription: "“\(drive.name)” isn’t the drive that was chosen. Nothing was changed.")
        }
        return device
    }

    private func failure(_ what: String) -> DriveHold.Failure { .init(errorDescription: "“\(name)” couldn’t be \(what): \(String(cString: strerror(errno))).") }

    /// - Parameter fill: puts the bytes for this place into the buffer, which is zero before.
    func write(count: Int64, at start: Int64, fill: (UnsafeMutableRawBufferPointer, Int64) throws -> Void, done: (Int) throws -> Void = { _ in }) throws {
        try pieces(count, start) { part, offset in
            memset(part.baseAddress!, 0, part.count)
            try fill(part, offset)
            var written = 0
            while written < part.count {
                let result = pwrite(descriptor, part.baseAddress! + written, part.count - written, offset + Int64(written))
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw failure("written") }
                written += result
            }
            try done(part.count)
        }
    }

    func checksum(count: Int64, at start: Int64, done: (Int) throws -> Void) throws -> Data {
        var hash = Checksum()
        try pieces(count, start) { part, offset in
            var read = 0
            while read < part.count {
                let result = pread(descriptor, part.baseAddress! + read, part.count - read, offset + Int64(read))
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw failure("read") }
                read += result
            }
            hash.update(UnsafeRawBufferPointer(part))
            try done(part.count)
        }
        return hash.value
    }

    /// Until the drive says that all of it is on its cells and not only in its memory. DKIOCSYNCHRONIZECACHE; some adapters don't know it.
    func finish() throws { if ioctl(descriptor, 0x2000_6416) != 0, ![ENOTSUP, ENOTTY, EOPNOTSUPP].contains(errno) { throw failure("written") } }

    private func pieces(_ count: Int64, _ start: Int64, _ work: (UnsafeMutableRawBufferPointer, Int64) throws -> Void) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.step, alignment: 1 << 14); defer { buffer.deallocate() }
        for offset in stride(from: start, to: start + count, by: Self.step) {
            try work(UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(min(Int64(Self.step), start + count - offset))]), offset)
        }
    }
}

/// Opens a file that belongs to root, after macOS has asked the user. authopen, a program of macOS, does the opening and hands the open file over; no part of this app ever runs as root.
nonisolated enum Permission {
    static func open(_ path: String, for reason: String) throws -> Int32 {
        let denied = DriveHold.Failure(errorDescription: "macOS has no permission to write to the drive. Nothing was changed.")
        var authorization: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authorization) == errAuthorizationSuccess, let authorization else { throw denied }
        defer { AuthorizationFree(authorization, []) }
        let right = "sys.openfile.readwrite.\(path)"
        let answer = right.withCString { right in
            reason.withCString { text in
                kAuthorizationEnvironmentPrompt.withCString { prompt in
                    var item = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0), words = AuthorizationItem(name: prompt, valueLength: strlen(text), value: UnsafeMutableRawPointer(mutating: text), flags: 0)
                    return withUnsafeMutablePointer(to: &item) { item in
                        withUnsafeMutablePointer(to: &words) { words in
                            var rights = AuthorizationRights(count: 1, items: item), environment = AuthorizationEnvironment(count: 1, items: words)
                            return AuthorizationCopyRights(authorization, &rights, &environment, [.interactionAllowed, .extendRights, .preAuthorize], nil)
                        }
                    }
                }
            }
        }
        guard answer == errAuthorizationSuccess else { throw denied }
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(authorization, &form) == errAuthorizationSuccess else { throw denied }

        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw denied }
        defer { close(ends[0]) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let process = Process(), input = Pipe(), output = FileHandle(fileDescriptor: ends[1], closeOnDealloc: false)
        process.executableURL = URL(filePath: "/usr/libexec/authopen")
        process.arguments = ["-stdoutpipe", "-extauth", "-o", String(O_RDWR), path]
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, FileHandle.nullDevice)
        do { try process.run() } catch { close(ends[1]); throw denied }
        close(ends[1])
        try? input.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &form) { Data($0) })
        try? input.fileHandleForWriting.close()
        let file = received(from: ends[0])
        process.waitUntilExit()
        guard let file else { throw denied }
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        return file
    }

    /// An open file that another program sends (SCM_RIGHTS). Nil: it ended without one.
    static func received(from socket: Int32) -> Int32? {
        var byte: UInt8 = 0
        // struct cmsghdr has 12 bytes, and what it carries begins at a multiple of 4
        let header = MemoryLayout<cmsghdr>.size, size = header + MemoryLayout<Int32>.size
        let control = UnsafeMutableRawBufferPointer.allocate(byteCount: 64, alignment: 8); defer { control.deallocate() }
        memset(control.baseAddress!, 0, control.count)
        return withUnsafeMutablePointer(to: &byte) { byte in
            var part = iovec(iov_base: byte, iov_len: 1)
            return withUnsafeMutablePointer(to: &part) { part in
                var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: part, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                var result: Int
                repeat { result = recvmsg(socket, &message, 0) } while result < 0 && errno == EINTR
                guard result >= 0, message.msg_controllen >= size else { return nil }
                let head = control.load(as: cmsghdr.self)
                guard head.cmsg_level == SOL_SOCKET, head.cmsg_type == SCM_RIGHTS, head.cmsg_len >= size else { return nil }
                return control.loadUnaligned(fromByteOffset: header, as: Int32.self)
            }
        }
    }
}

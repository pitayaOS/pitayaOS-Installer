import Darwin
import Foundation
import Synchronization

/// A program that the build starts, with everything that this starts in turn.
nonisolated struct Command: Sendable {
    var arguments: [String]
    var folder: URL
    var environment: [String: String]
    /// All its output goes there, at the end.
    var log: URL
    /// If it is given, what the program prints goes here instead, and only its errors into the log.
    var output: URL?

    struct Failure: Error {
        let status: Int32
    }

    /// The groups of all programs that run now.
    private static let running = Mutex<Set<pid_t>>([])

    /// Waits until every program has ended, after their tasks were cancelled. The longest it takes is a little more than the five seconds after which they are killed.
    static func allEnded() async {
        for _ in 0..<140 where running.withLock({ !$0.isEmpty }) { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Runs it to its end. If the task is cancelled, the program ends with all its children: Foundation's Process would leave a compiler running.
    func run() async throws {
        try Task.checkCancellation()
        let group = try start(), isRunning = Mutex(true), isCancelled = Mutex(false)
        Self.running.withLock { _ = $0.insert(group) }
        defer { Self.running.withLock { _ = $0.remove(group) } }
        let status = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    // Until it is collected below, its number belongs to nobody else
                    var info = siginfo_t(), status: Int32 = 0
                    while waitid(P_PID, id_t(group), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
                    isRunning.withLock { $0 = false }
                    // It is over, but one that it was just starting may have missed the signal
                    if isCancelled.withLock({ $0 }) { Self.endTheRest(of: group) }
                    while waitpid(group, &status, 0) == -1, errno == EINTR {}
                    continuation.resume(returning: status)
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
            @Sendable func end(_ signal: Int32) { isRunning.withLock { if $0 { kill(-group, signal) } } }
            end(SIGTERM)
            // Some don't listen
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { end(SIGKILL) }
        }
        try Task.checkCancellation()
        if status != 0 { throw Failure(status: status & 0x7F == 0 ? status >> 8 & 0xFF : 128 + (status & 0x7F)) }
    }

    /// As long as its first program isn't collected, the group's number belongs to nobody else. Each of the others is asked once, and those that are still there after five seconds are killed.
    private static func endTheRest(of group: pid_t) {
        var asked = Set<pid_t>()
        for round in 0..<100 {
            var numbers = [pid_t](repeating: 0, count: 4096)
            let count = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &numbers, Int32(numbers.count * MemoryLayout<pid_t>.size)) / Int32(MemoryLayout<pid_t>.size)
            let living = numbers.prefix(Int(max(0, count))).filter { number in
                var about = proc_bsdinfo()
                return number > 0 && number != group && proc_pidinfo(number, PROC_PIDTBSDINFO, 0, &about, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 && about.pbi_status != UInt32(SZOMB)
            }
            if living.isEmpty { return }
            for number in living where asked.insert(number).inserted || round == 99 { kill(number, round == 99 ? SIGKILL : SIGTERM) }
            usleep(50_000)
        }
    }

    /// Runs it to its end and gives back what it printed.
    func read() async throws -> Data {
        var command = self
        let file = URL.temporaryDirectory.appending(path: "output-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        command.output = file
        try await command.run()
        return try Data(contentsOf: file)
    }

    private func start() throws -> pid_t {
        func check(_ result: Int32) throws { if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) } }
        var files: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&files)); defer { posix_spawn_file_actions_destroy(&files) }
        try check(posix_spawnattr_init(&attributes)); defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_addchdir(&files, folder.path))
        try check(posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_addopen(&files, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600))
        try check(posix_spawn_file_actions_adddup2(&files, 1, 2))
        if let output { try check(posix_spawn_file_actions_addopen(&files, 1, output.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)) }
        // A group of its own, to end it as a whole, and none of the app's open files. Threads of Swift and Dispatch block signals, and the program would inherit that: nothing could end it
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none); sigfillset(&all)
        try check(posix_spawnattr_setsigmask(&attributes, &none))
        try check(posix_spawnattr_setsigdefault(&attributes, &all))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var argv = arguments.map { strdup($0) } + [nil], environ = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + environ).forEach { free($0) } }
        var process: pid_t = 0
        try check(posix_spawn(&process, arguments[0], &files, &attributes, &argv, &environ))
        return process
    }
}

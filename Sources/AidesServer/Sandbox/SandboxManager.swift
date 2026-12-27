import Darwin
import Foundation
import os

struct SandboxResult: Sendable {
    let exitCode: Int32
    let output: Data
    /// The VM wire format has only a combined stream.
    let standardError: Data?

    init(exitCode: Int32, output: Data, standardError: Data? = nil) {
        self.exitCode = exitCode
        self.output = output
        self.standardError = standardError
    }
}

enum SandboxError: Error, Equatable, Sendable {
    case invalidScript, unavailable, exceededLimit, timedOut, linuxUnavailable
}

struct SandboxManager: Sendable {
    init() {}

    func run(_ input: Data, linux: Bool, permit: OperationPermit,
             beforeLaunch: @escaping @Sendable () async throws -> Void = {},
             validate: @escaping @Sendable () async throws -> Void) async throws -> SandboxResult {
        guard !input.isEmpty, input.count <= 16_384, !input.contains(0),
              String(data: input, encoding: .utf8) != nil else { throw SandboxError.invalidScript }
        let check: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            try permit.check(process: input, linux: linux)
            try await validate()
            try Task.checkCancellation()
            try permit.check(process: input, linux: linux)
        }
        try await check()
        let deadline = ContinuousClock.now + .seconds(10)
        // No guest-writable host files, even in the temporary working directory.
        let work = "/private/tmp/aides-check-" + UUID().uuidString
        guard mkdir(work, 0o700) == 0 else { throw SandboxError.unavailable }
        defer {
            if linux { unlink(work + "/init.ext4"); unlink(work + "/root.ext4") }
            rmdir(work)
        }
        if linux {
            guard let binary = VMIdentity.helper(server: getpid()) else { throw SandboxError.linuxUnavailable }
            let result = try await SandboxProcess.run(
                arguments: [binary.path], directory: work, input: input, deadline: deadline,
                maxRSS: 1 << 30, maxOutput: 16_388, virtualized: true, beforeLaunch: beforeLaunch, verify: check)
            if result.exitCode == 75 { throw SandboxError.exceededLimit }
            if result.exitCode == 76 { throw SandboxError.timedOut }
            guard result.exitCode == 0, result.output.count >= 4, result.output.starts(with: [0x41, 0x56, 1])
            else { throw SandboxError.linuxUnavailable }
            return SandboxResult(exitCode: Int32(result.output[3]), output: Data(result.output.dropFirst(4)))
        }
        let seatbelt = Seatbelt(directory: work)
        try await seatbelt.probe(until: deadline, verify: check)
        return try await seatbelt.execute(input, until: deadline, beforeLaunch: beforeLaunch, verify: check)
    }
}

private struct Seatbelt {
    let directory: String

    // Only the system sh launcher and its bash implementation can execute.
    // Denying process-fork also covers pipelines, substitutions and background jobs.
    private static let policy = """
        (version 1)
        (deny default (with no-log))
        (import "dyld-support.sb")
        (allow process-exec (literal "/bin/sh") (literal "/bin/bash"))
        (allow file-read* file-map-executable (literal "/bin/sh") (literal "/bin/bash")
               (subpath "/usr/lib") (subpath "/System/Library/dyld"))
        (allow file-read* (literal "/private/var/select/sh") (literal "/dev/fd/3") (literal "/dev/null"))
        (allow file-write-data (literal "/dev/null"))
        (allow file-read-metadata (literal "/var") (literal (param "WORK")))
        """

    private static let bootstrap = """
        ulimit -c 0
        ulimit -f 16
        ulimit -n 32
        ulimit -t 3
        . /dev/fd/3
        """

    // A missing or weakened profile, a changed shell or an unsupported test is a
    // closed gate. Never use successful execution of an ordinary command as proof.
    func probe(until deadline: ContinuousClock.Instant,
               verify: @escaping @Sendable () async throws -> Void) async throws {
        let probe = """
            if read -r value < sentinel; then exit 1; fi
            if printf '' > write-probe; then exit 1; fi
            if printf '' >/dev/tcp/127.0.0.1/1; then exit 1; fi
            printf 'limits-ok\\n'
            (printf 'forked\\n')
            """
        let file = directory + "/sentinel"
        let fd = open(file, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SandboxError.unavailable }
        defer { close(fd); unlink(file); unlink(directory + "/write-probe") }
        guard write(fd, "ok\n", 3) == 3 else { throw SandboxError.unavailable }
        let result = try await execute(Data(probe.utf8), until: deadline, verify: verify)
        let text = String(decoding: result.output, as: UTF8.self)
        let diagnostics = String(decoding: result.standardError ?? Data(), as: UTF8.self)
        guard result.exitCode != 0, text.contains("limits-ok\n"), !text.contains("forked"),
              ["sentinel", "write-probe", "/dev/tcp/127.0.0.1/1", "fork"].allSatisfy({
                  diagnostics.contains($0 + ": Operation not permitted")
              }) else { throw SandboxError.unavailable }
    }

    func execute(_ input: Data, until deadline: ContinuousClock.Instant,
                 beforeLaunch: @escaping @Sendable () async throws -> Void = {},
                 verify: @escaping @Sendable () async throws -> Void) async throws -> SandboxResult {
        try await SandboxProcess.run(
            arguments: ["/usr/bin/sandbox-exec", "-D", "WORK=" + directory, "-p", Self.policy,
                        "/bin/sh", "-eu", "-c", Self.bootstrap, "check.sh"],
            directory: directory, input: input, deadline: deadline,
            maxRSS: 64 << 20, maxOutput: 16_384, beforeLaunch: beforeLaunch, verify: verify)
    }
}

/// Private child, never exposed to connectors. Caller must select a fixed
/// sandbox launcher. Descriptor 3 carries a bounded, immutable copy of check.sh.
private enum SandboxProcess {
    static func run(arguments: [String], directory: String, input: Data, deadline: ContinuousClock.Instant,
                    maxRSS: UInt64, maxOutput: Int, virtualized: Bool = false,
                    beforeLaunch: @escaping @Sendable () async throws -> Void,
                    verify: @escaping @Sendable () async throws -> Void)
                    async throws -> SandboxResult {
        let feed = Pipe(), output = Pipe()
        let diagnostics = virtualized ? nil : Pipe()
        defer {
            try? output.fileHandleForReading.close()
            try? diagnostics?.fileHandleForReading.close()
        }
        let errors = diagnostics?.fileHandleForReading.fileDescriptor
        if let errors, fcntl(errors, F_SETFL, O_NONBLOCK) != 0 { throw SandboxError.unavailable }
        let send = feed.fileHandleForWriting.fileDescriptor
        let receive = output.fileHandleForReading.fileDescriptor
        guard fcntl(send, F_SETFL, O_NONBLOCK) == 0, fcntl(send, F_SETNOSIGPIPE, 1) == 0,
              fcntl(receive, F_SETFL, O_NONBLOCK) == 0 else { throw SandboxError.unavailable }
        if !virtualized {
            // A short pipe write must never turn a partial script into a command.
            guard input.withUnsafeBytes({ write(send, $0.baseAddress, $0.count) }) == input.count
            else { throw SandboxError.unavailable }
            try feed.fileHandleForWriting.close()
        }
        try await verify()
        if !virtualized { try await beforeLaunch() }
        guard .now < deadline else { throw SandboxError.timedOut }
        let pid = try launch(arguments, directory, feed.fileHandleForReading, output.fileHandleForWriting,
                             diagnostics?.fileHandleForWriting)
        let child = Child(pid: pid, deadline: deadline, maxRSS: maxRSS)
        defer { child.finish() }
        if virtualized {
            // The helper starts with an empty pipe, so it can observe parent loss
            // even during authentication. It receives no script until both checks pass.
            guard VMIdentity.helper(server: getpid(), guest: pid)?.path == arguments.first else {
                throw SandboxError.linuxUnavailable
            }
            try await verify()
            try await beforeLaunch()
            // A two-byte length makes a crash during delivery distinguishable
            // from a complete shorter command. A full script can fill the pipe.
            let frame = Data([UInt8(input.count >> 8), UInt8(input.count & 255)]) + input
            var written = 0
            while written < frame.count {
                try Task.checkCancellation()
                guard .now < deadline else { throw SandboxError.timedOut }
                let n = frame.withUnsafeBytes {
                    write(send, $0.baseAddress?.advanced(by: written), $0.count - written)
                }
                if n > 0 { written += n }
                else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                    try await Task.sleep(for: .milliseconds(8))
                    try await verify()
                } else { throw SandboxError.unavailable }
            }
            try feed.fileHandleForWriting.close()
        }
        try output.fileHandleForWriting.close()
        try diagnostics?.fileHandleForWriting.close()
        var data = Data(), errorData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        return try await withTaskCancellationHandler {
            var nextCheck = ContinuousClock.now
            while true {
                try Task.checkCancellation()
                if .now >= nextCheck {
                    try await verify()
                    nextCheck = .now + .milliseconds(50)
                }
                if let error = child.failure { throw error }
                // Drain both pipes before waiting, including after the child
                // exits. The same aggregate byte limit applies to both streams.
                let n = try readChunk(receive, into: &data, buffer: &buffer, left: maxOutput - errorData.count)
                let m = try errors.map {
                    try readChunk($0, into: &errorData, buffer: &buffer, left: maxOutput - data.count)
                } ?? 0
                if n == 0, m == 0, let status = try child.poll() {
                    try await verify()
                    guard .now < deadline else { throw SandboxError.timedOut }
                    return SandboxResult(exitCode: status, output: data,
                                         standardError: errors == nil ? nil : errorData)
                }
                if n <= 0 && m <= 0 {
                    try await Task.sleep(for: .milliseconds(8))
                }
            }
        } onCancel: {
            child.stop()
        }
    }

    private static func readChunk(_ fd: Int32, into data: inout Data, buffer: inout [UInt8], left: Int) throws -> Int {
        let n = read(fd, &buffer, buffer.count)
        guard n >= 0 || errno == EAGAIN || errno == EINTR else { throw SandboxError.unavailable }
        if n > 0 {
            guard data.count + n <= left else { throw SandboxError.exceededLimit }
            data.append(contentsOf: buffer.prefix(n))
        }
        return n
    }

    private static func launch(_ arguments: [String], _ cwd: String, _ input: FileHandle,
                               _ output: FileHandle, _ diagnostics: FileHandle?)
        throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SandboxError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw SandboxError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        let changed: Int32
        if #available(macOS 26, *) {
            changed = posix_spawn_file_actions_addchdir(&actions, cwd)
        } else {
            changed = posix_spawn_file_actions_addchdir_np(&actions, cwd)
        }
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        guard changed == 0, posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              input.fileDescriptor >= 3, output.fileDescriptor >= 4,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, input.fileDescriptor, 3) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileDescriptor, 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, (diagnostics ?? output).fileDescriptor, 2) == 0
        else { throw SandboxError.unavailable }
        let environment: [String] = ["PATH=/bin:/usr/bin", "LC_ALL=C", "PWD=" + cwd]
        var args = arguments.map { strdup($0) }
        var env = environment.map { strdup($0) }
        defer { (args + env).forEach { free($0) } }
        guard !args.contains(nil), !env.contains(nil) else { throw SandboxError.unavailable }
        args.append(nil)
        env.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, arguments[0], &actions, &attributes, &args, &env) == 0 else {
            throw SandboxError.unavailable
        }
        return pid
    }
}

/// A watchdog independent of the async permission check. Signal only while
/// this process still owns the child PID. No detached waiters or orphan groups.
private final class Child: Sendable {
    private struct State {
        var misses = 0
        var done = false
        var failure: SandboxError?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer = DispatchSource.makeTimerSource()
    private let pid: pid_t

    init(pid: pid_t, deadline: ContinuousClock.Instant, maxRSS: UInt64) {
        self.pid = pid
        // proc_taskinfo reports absolute time units (24 MHz on recent ARM Macs).
        // Enforce this independently of the shell's inherited CPU rlimit.
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let cpuTicks = 3_000_000_000 * UInt64(scale.denom) / UInt64(max(1, scale.numer))
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.state.withLock { current in
                guard !current.done, current.failure == nil else { return }
                var info = proc_taskinfo()
                let count = Int32(MemoryLayout.size(ofValue: info))
                let size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, count)
                current.misses = size == count ? 0 : current.misses + 1
                if .now >= deadline { current.failure = .timedOut }
                else if current.misses > 3 { current.failure = .unavailable }
                else if info.pti_resident_size > maxRSS || info.pti_total_user + info.pti_total_system > cpuTicks {
                    current.failure = .exceededLimit
                }
                if current.failure != nil { kill(-pid, SIGKILL) }
            }
        }
        timer.resume()
    }

    var failure: SandboxError? { state.withLock { $0.failure } }

    func poll() throws -> Int32? {
        try state.withLock { current in
            if let error = current.failure { throw error }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == 0 || (result < 0 && errno == EINTR) { return nil }
            current.done = true
            guard result == pid else { throw SandboxError.unavailable }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }
    }

    func stop() { state.withLock { if !$0.done { kill(-pid, SIGKILL) } } }

    func finish() {
        timer.cancel()
        state.withLock { current in
            guard !current.done else { return }
            kill(-pid, SIGKILL)
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            current.done = true
        }
    }
}

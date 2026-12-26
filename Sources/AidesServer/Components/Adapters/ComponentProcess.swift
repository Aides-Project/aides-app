import AidesCore
import Darwin
import Foundation
import os

/// Private, bounded stdio transport. The profile is selected by the host, never
/// assembled from component strings. Each child has its own process group.
final class ComponentProcess: Sendable {
    private static let policy = """
        (version 1)
        (deny default (with no-log))
        (import "dyld-support.sb")
        (allow process-exec (literal (param "PROGRAM")))
        (allow file-read* file-map-executable (literal (param "PROGRAM"))
               (subpath "/usr/lib") (subpath "/System/Library/dyld"))
        (allow file-read* file-write-data (literal "/dev/null"))
        """

    // No subtree access. ls may enumerate only the
    // host-validated directory. No exec outside the single permitted binary, no fork.
    private static let folder = """
        (allow file-read* (literal (param "ROOT")))
        (allow file-read-metadata (subpath (param "ROOT")))
        """

    // CoreCLR resolves its own executable and queries the page size at startup.
    // No directory content, process launch, Mach service or network grants.
    private static let formatRuntime = """
        (allow file-read-metadata (path-ancestors (param "PROGRAM")))
        (allow sysctl-read (sysctl-name-prefix "hw.pagesize")
               (sysctl-name "hw.ncpu" "hw.memsize" "hw.logicalcpu" "hw.physicalcpu" "hw.activecpu" "kern.osrelease"))
        """

    // CoreText otherwise silently loses the text layer of PDFs with standard
    // unembedded fonts. Only the immutable system font registry and font files,
    // never user fonts, font services or an executable mapping.
    private static let nativeFonts = """
        (allow file-read-metadata (subpath "/System/Library/Frameworks/ApplicationServices.framework"))
        (allow file-read*
            (literal "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/ATS.framework/Versions/A/Resources")
            (literal "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/ATS.framework/Versions/A/Resources/ReadOnlyDB/fontregistry.readonly")
            (regex #"^/System/Library/Fonts/.+[.](ttf|ttc|otf)$"))
        """

    // Only a disposable host-created Git snapshot. Never pass a grant root here.
    // No fork, network, credential service, developer shell or PATH lookup.
    private static let gitSnapshot = """
        (allow file-read* (subpath "/usr/share/i18n"))
        (allow file-read-metadata (path-ancestors (param "ROOT"))
            (path-ancestors (param "PROGRAM")))
        (allow file-read* file-write* (subpath (param "ROOT")))
        (allow sysctl-read (sysctl-name "hw.ncpu" "hw.logicalcpu" "hw.activecpu" "kern.osrelease"))
        """

    private let deadline: ContinuousClock.Instant
    private let byteLimit: Int
    private let pid: pid_t
    private let input: FileHandle
    private let output: FileHandle
    private let diagnostics: FileHandle?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer: DispatchSourceTimer

    private struct State {
        var exit: Int32?
        var failure: ComponentAdapterError?
        var bytes = 0
        var missedChecks = 0
    }

    init(program: String, arguments: [String] = [], directory: Int32? = nil, timeout: Duration = .seconds(8),
         formatWorker: Bool = false, gitSnapshot: Bool = false, commandDiagnostics: Bool = false) throws {
        guard !commandDiagnostics || (!formatWorker && !gitSnapshot && directory != nil &&
            ComponentExecutionContract.allowsProgram(program, arguments: arguments)) else { throw ComponentAdapterError.denied }
        guard !gitSnapshot || (directory != nil && GitTool.programs.contains(program))
        else { throw ComponentAdapterError.denied }
        guard !formatWorker || directory == nil else { throw ComponentAdapterError.denied }
        guard timeout > .zero else { throw ComponentAdapterError.limit }
        deadline = ContinuousClock.now + timeout
        byteLimit = (formatWorker ? 66 : 4) << 20
        let feed = Pipe(), stream = Pipe()
        input = feed.fileHandleForWriting
        output = stream.fileHandleForReading
        let errors = commandDiagnostics ? Pipe() : nil
        diagnostics = errors?.fileHandleForReading
        if let diagnostics, fcntl(diagnostics.fileDescriptor, F_SETFL, O_NONBLOCK) != 0 {
            throw ComponentAdapterError.unavailable
        }
        guard fcntl(input.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(output.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw ComponentAdapterError.unavailable }
        guard let canonical = realpath(program, nil) else { throw ComponentAdapterError.unavailable }
        defer { free(canonical) }
        let program = String(cString:canonical)
        var command = ["/usr/bin/sandbox-exec", "-D", "PROGRAM=" + program]
        var profile = Self.policy
        if formatWorker {
            profile += "\n" + Self.formatRuntime
            if program.hasSuffix("/AidesFormatRunner") { profile += "\n" + Self.nativeFonts }
        }
        if let directory {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(directory, F_GETPATH, &path) == 0 else { throw ComponentAdapterError.conflict }
            let root = String(decoding: path.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
            command += ["-D", "ROOT=" + root]
            profile += "\n" + (gitSnapshot ? Self.gitSnapshot : Self.folder)
        }
        command += ["-p", profile, program] + arguments
        guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
        pid = try Self.launch(command, directory, feed.fileHandleForReading.fileDescriptor,
                              stream.fileHandleForWriting.fileDescriptor, formatWorker, gitSnapshot,
                              diagnostics: errors?.fileHandleForWriting.fileDescriptor)
        try? errors?.fileHandleForWriting.close()
        try? feed.fileHandleForReading.close()
        try? stream.fileHandleForWriting.close()
        var clock = mach_timebase_info_data_t()
        mach_timebase_info(&clock)
        let maxMemory: UInt64 = (formatWorker ? 384 : 96) << 20
        let cpu = UInt64(formatWorker ? 8 : 3) * 1_000_000_000 * UInt64(clock.denom) / UInt64(max(1, clock.numer))
        // A failed launch must never release an inactive dispatch source.
        timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            state.withLock { state in
                guard state.exit == nil, state.failure == nil else { return }
                // A short-lived child may have exited before its reader was
                // rescheduled. A zombie has no resource sample. Reap it here
                // under the same lock as wait() before counting missed probes.
                var status:Int32 = 0
                if waitpid(pid, &status, WNOHANG) == pid {
                    let signal = status & 127
                    state.exit = signal == 0 ? (status >> 8) & 255 : 128 + signal
                    return
                }
                var info = proc_taskinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                let known = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size
                state.missedChecks = known ? 0 : state.missedChecks + 1
                if .now >= deadline || info.pti_resident_size > maxMemory || info.pti_total_user + info.pti_total_system > cpu {
                    state.failure = .limit
                }
                else if state.missedChecks > 5 { state.failure = .unavailable }
                if state.failure != nil { kill(-pid, SIGKILL) }
            }
        }
        timer.resume()
    }

    deinit { finish() }

    func finish() {
        timer.cancel()
        state.withLock { state in
            guard state.exit == nil else { return }
            kill(-pid, SIGKILL)
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            state.exit = -1
        }
    }

    private static func launch(_ command: [String], _ directory: Int32?, _ input: Int32, _ output: Int32, _ formatWorker: Bool,
                               _ gitSnapshot: Bool, diagnostics: Int32?) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw ComponentAdapterError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw ComponentAdapterError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        let change: Int32
        if #available(macOS 26, *) {
            if let directory { change = posix_spawn_file_actions_addfchdir(&actions, directory) }
            else { change = posix_spawn_file_actions_addchdir(&actions, "/") }
        } else {
            if let directory { change = posix_spawn_file_actions_addfchdir_np(&actions, directory) }
            else { change = posix_spawn_file_actions_addchdir_np(&actions, "/") }
        }
        let stderrAction = diagnostics.map { posix_spawn_file_actions_adddup2(&actions, $0, 2) } ??
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        guard change == 0, stderrAction == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, input, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, 1) == 0 else {
            throw ComponentAdapterError.unavailable
        }
        var args = command.map { (value: String) in strdup(value) }
        var env = [strdup("LC_ALL=C")]
        if formatWorker {
            env += [strdup("DOTNET_EnableDiagnostics=0"), strdup("DOTNET_GCHeapHardLimit=10000000")]
        }
        if gitSnapshot {
            env += ["GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_ATTR_NOSYSTEM=1",
                    "GIT_TERMINAL_PROMPT=0", "GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1",
                    "GIT_ALLOW_PROTOCOL=", "GIT_OPTIONAL_LOCKS=0", "HOME=/dev/null", "TZ=UTC"]
                .map { (value: String) in strdup(value) }
        }
        defer { (args + env).forEach { free($0) } }
        guard !args.contains(nil), !env.contains(nil) else { throw ComponentAdapterError.unavailable }
        args.append(nil)
        env.append(nil)
        var child: pid_t = 0
        guard posix_spawn(&child, command[0], &actions, &attributes, &args, &env) == 0 else {
            throw ComponentAdapterError.unavailable
        }
        return child
    }

    private func budget(_ n: Int) throws {
        try Task.checkCancellation()
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            // A fast child can exit before the first watchdog tick.
            guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
            state.bytes += n
            guard state.bytes <= byteLimit else { throw ComponentAdapterError.limit }
        }
    }

    func write(_ value: ComponentJSON) async throws {
        var data = try JSONEncoder().encode(value)
        guard data.count < 1 << 20 else { throw ComponentAdapterError.limit }
        data.append(10)
        try await writeBytes(data)
    }

    func writeBytes(_ data: Data) async throws {
        var offset = 0
        try budget(data.count)
        while offset < data.count {
            try budget(0)
            let n = data.withUnsafeBytes { Darwin.write(input.fileDescriptor, $0.baseAddress?.advanced(by: offset), $0.count-offset) }
            if n > 0 { offset += n }
            else if n < 0 && (errno == EAGAIN || errno == EINTR) { try await Task.sleep(for: .milliseconds(5)) }
            else { throw ComponentAdapterError.failed }
        }
    }

    func receive(line: Bool, limit: Int = 1 << 20) async throws -> Data {
        try await receive(output, line: line, limit: limit)
    }

    func receiveDiagnostics() async throws -> Data {
        guard let diagnostics else { return Data() }
        return try await receive(diagnostics, line: false, limit: 16 << 10)
    }

    private func receive(_ stream: FileHandle, line: Bool, limit: Int) async throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var result = Data()
        while true {
            try budget(0)
            let n = Darwin.read(stream.fileDescriptor, &buffer, buffer.count)
            if n > 0 {
                try budget(n)
                guard result.count + n <= limit else { throw ComponentAdapterError.limit }
                result.append(contentsOf: buffer.prefix(n))
                if line, let index = result.firstIndex(of: 10) {
                    guard index == result.endIndex - 1 else { throw ComponentAdapterError.invalid }
                    result.removeLast()
                    return result
                }
            } else if n == 0 {
                if line { throw ComponentAdapterError.failed }
                return result
            } else if errno == EAGAIN || errno == EINTR {
                try await Task.sleep(for: .milliseconds(5))
            } else { throw ComponentAdapterError.failed }
        }
    }

    func wait() async throws -> Int32 {
        try? input.close()
        while true {
            try budget(0)
            let status = try state.withLock { state -> Int32? in
                if let exit = state.exit { return exit }
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == 0 || (result < 0 && errno == EINTR) { return nil }
                state.exit = -1
                guard result == pid else { throw ComponentAdapterError.failed }
                let signal = status & 127
                state.exit = signal == 0 ? (status >> 8) & 255 : 128 + signal
                return state.exit
            }
            if let status {
                try budget(0)
                return status
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

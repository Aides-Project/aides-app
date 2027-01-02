import Darwin
import Foundation

/// Owned and serviced only by HostTerminal. The child is a new session leader.
/// Its PID stays reserved until the last group signal has been sent.
final class TerminalProcess {
    private let pid: pid_t
    private var master: Int32
    private let slave: Int32
    private(set) var exitCode: Int32?
    private(set) var cleanup: Task<Void, Never>?

    #if DEBUG
    // A test can delay observation, never manufacture a foreground group.
    @TaskLocal static var hideForegroundGroup = false
    #endif

    var hasForegroundGroup: Bool {
        #if DEBUG
        if Self.hideForegroundGroup { return false }
        #endif
        return master >= 0 && tcgetpgrp(master) > 0
    }

    private static func size(columns: Int, rows: Int) throws -> winsize {
        guard (1...1000).contains(columns), (1...1000).contains(rows) else { throw TerminalAccessError.invalid }
        return winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
    }

    func resize(columns: Int, rows: Int) throws {
        guard master >= 0, exitCode == nil else { throw TerminalAccessError.missing }
        var value = try Self.size(columns: columns, rows: rows)
        guard ioctl(master, TIOCSWINSZ, &value) == 0 else { throw TerminalAccessError.failed }
    }

    init(command: String, home: URL, directory: String, temporary: URL, executable: URL,
         columns: Int, rows: Int) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var size = try Self.size(columns: columns, rows: rows)
        // Kernel PTY / descriptor exhaustion happens before any child exists.
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            if [EAGAIN, EMFILE, ENFILE, ENOSPC].contains(errno) { throw TerminalAccessError.busy }
            throw TerminalAccessError.notStarted
        }
        // Darwin flushes unread output on the last slave close, including short-lived commands.
        self.slave = slave
        do {
            // Text frames already handle CR and LF. Avoid Darwin inserting a
            // second CR when the kernel retries a newline at a PTY queue boundary.
            var mode = termios()
            guard tcgetattr(slave, &mode) == 0 else { throw TerminalAccessError.notStarted }
            mode.c_oflag &= ~tcflag_t(ONLCR)
            guard tcsetattr(slave, TCSANOW, &mode) == 0 else { throw TerminalAccessError.notStarted }
            let current = fcntl(master, F_GETFL)
            guard current >= 0, fcntl(master, F_SETFL, current | O_NONBLOCK) == 0,
                  fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(slave, F_SETFD, FD_CLOEXEC) == 0
            else { throw TerminalAccessError.notStarted }
            self.pid = try Self.spawn(command, slave, home: home.path, cwd: directory,
                                      tmp: temporary.path, executable: executable.path)
            self.master = master
        } catch {
            Darwin.close(master)
            Darwin.close(slave)
            throw error
        }
    }

    private static func spawn(_ command: String, _ slave: Int32, home: String, cwd: String,
                              tmp: String, executable: String) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw TerminalAccessError.notStarted }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw TerminalAccessError.notStarted }
        defer { posix_spawnattr_destroy(&attributes) }
        let changed: Int32
        if #available(macOS 26, *) {
            changed = posix_spawn_file_actions_addchdir(&actions, cwd)
        } else {
            changed = posix_spawn_file_actions_addchdir_np(&actions, cwd)
        }
        var empty = sigset_t()
        var defaults = sigset_t()
        sigemptyset(&empty)
        sigfillset(&defaults)
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        guard changed == 0, posix_spawnattr_setflags(&attributes, Int16(flags)) == 0,
              posix_spawnattr_setsigmask(&attributes, &empty) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawn_file_actions_adddup2(&actions, slave, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, slave, 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, slave, 2) == 0
        else { throw TerminalAccessError.notStarted }

        // No login profiles, host process environment, agent sockets or extra descriptors.
        let arguments = [executable, "terminal-session", command]
        let environment = [
            "HOME=" + home, "PWD=" + cwd, "TMPDIR=" + tmp + "/", "TERM=dumb",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "PS1=> ", "PS2=... ", "ZDOTDIR=/var/empty", "HISTFILE=/dev/null", "LC_ALL=en_US.UTF-8"
        ]
        var argv = arguments.map { strdup($0) }
        var envp = environment.map { strdup($0) }
        defer { (argv + envp).forEach { free($0) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw TerminalAccessError.notStarted }
        argv.append(nil)
        envp.append(nil)
        var child: pid_t = 0
        let result = posix_spawn(&child, arguments[0], &actions, &attributes, &argv, &envp)
        if [EAGAIN, EMFILE, ENFILE].contains(result) { throw TerminalAccessError.busy }
        guard result == 0 else { throw TerminalAccessError.notStarted }
        return child
    }

    /// Early local child entry. Darwin needs TIOCSCTTY in the new session leader.
    /// Use posix_spawn + exec instead of running Swift in a fork of the threaded server.
    static func runShell() -> Never {
        guard CommandLine.argc == 3, getsid(0) == getpid(), isatty(0) == 1,
              ioctl(0, TIOCSCTTY, 0) == 0 else { _exit(EX_OSERR) }
        let arguments = ["/bin/zsh", "-f", "+m", "-c"]
        var argv = arguments.map { strdup($0) }
        guard !argv.contains(nil) else { _exit(EX_OSERR) }
        argv.append(CommandLine.unsafeArgv[2])
        argv.append(nil)
        execv("/bin/zsh", &argv)
        _exit(EX_OSERR)
    }

    func read(_ buffer: inout [UInt8]) -> Int {
        guard master >= 0 else { return 0 }
        let count = Darwin.read(master, &buffer, buffer.count)
        return count > 0 ? count : 0
    }

    func write(_ bytes: Data) throws -> Int {
        guard exitCode == nil, master >= 0 else { throw TerminalAccessError.missing }
        let sent = bytes.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
        if sent >= 0 { return sent }
        if errno == EAGAIN || errno == EINTR { return 0 }
        throw TerminalAccessError.failed
    }

    func poll() throws {
        guard exitCode == nil else { return }
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WNOHANG | WNOWAIT | WEXITED)
        if result != 0 {
            if errno == EINTR { return }
            if errno == ECHILD { exitCode = 1 }
            throw TerminalAccessError.failed
        }
        guard info.si_pid == pid else { return }
        signalJobs()
        exitCode = Self.reap(pid)
    }

    private static func processes(_ kind: UInt32, _ value: UInt32) -> ArraySlice<pid_t> {
        let length = proc_listpids(kind, value, nil, 0)
        guard length > 0 else { return [] }
        var result = [pid_t](repeating: 0, count: Int(length) / MemoryLayout<pid_t>.stride + 16)
        let bytes = result.withUnsafeMutableBytes {
            proc_listpids(kind, value, $0.baseAddress, Int32($0.count))
        }
        return result.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.stride)
    }

    private struct Child: Equatable {
        let pid: pid_t
        let parent: pid_t
        let started: UInt64
        var connected: Bool { Child(pid, parent: parent) == self }

        init?(_ pid: pid_t, parent: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_ppid == UInt32(parent) else { return nil }
            self.pid = pid
            self.parent = parent
            started = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        }
    }

    /// A tool can create its own session while the shell still waits for it.
    /// Walk only our live tree on cancellation. Verify parent and birth time
    /// before visiting or signalling a PID, and stop leaves before their parents.
    private func stopDescendants() {
        var jobs = [Child]()
        var seen: Set<pid_t> = [pid]
        func collect(_ parent: pid_t) {
            for id in Self.processes(UInt32(PROC_PPID_ONLY), UInt32(parent)) where seen.insert(id).inserted {
                if let child = Child(id, parent: parent) { jobs.append(child) }
            }
        }
        collect(pid)
        var cursor = 0
        while cursor < jobs.count {
            let child = jobs[cursor]
            cursor += 1
            if child.connected { collect(child.pid) }
        }
        for job in jobs.reversed() where job.connected { kill(job.pid, SIGKILL) }
    }

    private func signalJobs() {
        // Job-control shells may have created additional groups on this tty.
        var metadata = stat()
        if fstat(slave, &metadata) == 0 {
            for job in Self.processes(UInt32(PROC_TTY_ONLY), UInt32(bitPattern: metadata.st_rdev))
            where job > 1 && job != pid && getsid(job) == pid {
                kill(job, SIGKILL)
            }
        }
        kill(-pid, SIGKILL)
    }

    private static func reap(_ child: pid_t) -> Int32 {
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(child, &status, 0) } while result == -1 && errno == EINTR
        guard result == child else { return 1 }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    func terminate(timeout: Bool = false) {
        guard exitCode == nil else { return }
        // Do not let a waiting shell advance to the next command when a child dies.
        kill(-pid, SIGSTOP)
        stopDescendants()
        signalJobs()
        exitCode = timeout ? 124 : 128 + SIGKILL
        closeDescriptors()
        // Closing the pty unblocks output drain. Do not block the actor on waitpid.
        cleanup = Task { [pid] in
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    _ = TerminalProcess.reap(pid)
                    continuation.resume()
                }
            }
        }
    }

    func closeDescriptors() {
        guard master >= 0 else { return }
        Darwin.close(master)
        Darwin.close(slave)
        master = -1
    }

    deinit {
        terminate()
        closeDescriptors()
    }
}

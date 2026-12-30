import Foundation

/// One instance per authorized foreground turn. The owner checks grants before
/// each operation and separately decides whether a frame may leave the host.
/// Never persist a session ID or resolve one outside this instance.
actor HostTerminal: TerminalAccess {
    private final class Session {
        let process: TerminalProcess
        let deadline: ContinuousClock.Instant
        var output = TerminalOutput()
        var input = Data()
        var starting = true
        var busy = false
        var failed = false
        var monitor: Task<Void, Never>?
        var readTimer: Task<Void, Error>?

        init(_ process: TerminalProcess, deadline: ContinuousClock.Instant) {
            self.process = process
            self.deadline = deadline
        }

        func stop(timeout: Bool = false) {
            monitor?.cancel()
            readTimer?.cancel()
            process.terminate(timeout: timeout)
            process.closeDescriptors()
            output.finish()
            input.removeAll()
        }

        deinit { monitor?.cancel() }
    }

    private let home: URL
    private let temporary: URL
    private let timeout: Duration
    private var closed = false
    private var sessions: [UUID: Session] = [:]
    private var buffer = [UInt8](repeating: 0, count: 8192)

    init() {
        home = FileManager.default.homeDirectoryForCurrentUser
        temporary = FileManager.default.temporaryDirectory
        timeout = .seconds(30 * 60)
    }

    init(directory: URL, timeout: Duration = .seconds(10)) {
        home = directory
        self.temporary = directory
        self.timeout = timeout
    }

    func start(command: String) async throws -> TerminalFrame {
        try await start(command: command, directory: nil, columns: 100, rows: 32)
    }

    /// The working directory is a literal host path, never a shell fragment.
    func start(command: String, directory: String?, columns: Int, rows: Int) async throws -> TerminalFrame {
        guard !closed else { throw TerminalAccessError.closed }
        try Task.checkCancellation()
        guard !command.utf8.contains(0), command.utf8.count <= 64 * 1024,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw TerminalAccessError.invalid }
        if let directory {
            guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { throw TerminalAccessError.invalid }
        }
        guard sessions.values.count(where: { $0.process.exitCode == nil }) < 4 else { throw TerminalAccessError.busy }
        var eviction: UUID?
        if sessions.count >= 12 {
            guard let expired = sessions.filter({
                !$0.value.busy && $0.value.process.exitCode != nil && !$0.value.output.hasOutput
            }).min(by: { $0.value.deadline < $1.value.deadline }) else { throw TerminalAccessError.busy }
            eviction = expired.key
        }
        let bundle = Bundle(for: TerminalProcess.self)
        let executable = bundle.bundleURL.pathExtension == "xctest"
            ? bundle.bundleURL.deletingLastPathComponent().appending(path: "AidesServer")
            : Bundle.main.executableURL
        guard let executable else { throw TerminalAccessError.failed }
        let process = try TerminalProcess(command: command, home: home, directory: directory ?? home.path,
                                          temporary: temporary, executable: executable, columns: columns, rows: rows)
        let id = UUID()
        let session = Session(process, deadline: .now + timeout)
        if let eviction { sessions[eviction] = nil }
        sessions[id] = session
        session.monitor = Task { [weak self] in
            while !Task.isCancelled, let delay = await self?.service(id) {
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
        }
        return try await exchange(id: id, launching: true)
    }

    /// Resizing may prompt a foreground program to redraw. Leave its output for read.
    func resize(id: UUID, columns: Int, rows: Int) async throws {
        guard !closed else { throw TerminalAccessError.closed }
        try Task.checkCancellation()
        guard let session = sessions[id] else { throw TerminalAccessError.missing }
        guard !session.starting else { throw TerminalAccessError.busy }
        try session.process.resize(columns: columns, rows: rows)
    }

    func read(id: UUID) async throws -> TerminalFrame { try await exchange(id: id) }

    /// This turn only. Inspecting a page never pulls data from the PTY or
    /// changes the next read, and is subject to the same output sharing grant.
    func scrollback(id: UUID, offset: Int?) async throws -> TerminalScrollback {
        guard !closed else { throw TerminalAccessError.closed }
        try Task.checkCancellation()
        guard let session = sessions[id] else { throw TerminalAccessError.missing }
        guard !session.failed else { throw TerminalAccessError.failed }
        return try session.output.scrollback(offset: offset)
    }

    /// A read deadline does not extend the session or terminate a quiet command.
    func read(id: UUID, waitSeconds: Int) async throws -> TerminalFrame {
        guard [1, 5, 15, 30].contains(waitSeconds) else { throw TerminalAccessError.invalid }
        return try await exchange(id: id, readWait: .seconds(waitSeconds))
    }

    /// Exact PTY bytes. Callers must include a newline to submit a line.
    func write(id: UUID, input: String) async throws -> TerminalFrame {
        try await exchange(id: id, input: input)
    }

    private func exchange(id: UUID, input: String? = nil, launching: Bool = false,
                          readWait: Duration? = nil) async throws -> TerminalFrame {
        guard !closed else { throw TerminalAccessError.closed }
        guard let session = sessions[id] else { throw TerminalAccessError.missing }
        guard !session.busy else { throw TerminalAccessError.busy }
        session.busy = true
        defer { session.busy = false }
        do {
            try Task.checkCancellation()
            if launching {
                // Once spawned, timing out the first observation cannot undo
                // the command. Return its live ID without granting input yet.
                let startup = ContinuousClock.now + .seconds(3)
                while !closed && session.process.exitCode == nil && session.starting && .now < startup {
                    try await Task.sleep(for: .milliseconds(15))
                }
            }
            if let input {
                guard session.process.exitCode == nil else { throw TerminalAccessError.missing }
                guard !session.starting else { throw TerminalAccessError.busy }
                guard !input.isEmpty, input.utf8.count <= 16 * 1024 else { throw TerminalAccessError.invalid }
                guard session.input.count + input.utf8.count <= 64 * 1024 else { throw TerminalAccessError.busy }
                session.input.append(contentsOf: input.utf8)
            }
            if let readWait {
                if session.process.exitCode == nil && !session.output.hasOutput {
                    // The existing PTY monitor wakes this one reader. Cancelling
                    // its timer on output is distinct from cancelling the caller.
                    let deadline = ContinuousClock.now + readWait
                    let timer = Task { try await Task.sleep(until: deadline, clock: .continuous) }
                    session.readTimer = timer
                    await withTaskCancellationHandler {
                        _ = await timer.result
                    } onCancel: {
                        timer.cancel()
                    }
                    session.readTimer = nil
                }
            } else if !launching || !session.starting {
                let until = ContinuousClock.now + .milliseconds(250)
                while !closed && session.process.exitCode == nil && .now < until {
                    let received = session.output.hasOutput
                    try await Task.sleep(for: .milliseconds(15))
                    if received { break }
                }
            }
            await session.process.cleanup?.value
            try Task.checkCancellation()
            guard !closed else { throw TerminalAccessError.closed }
            guard !session.failed else { throw TerminalAccessError.failed }
            return frame(id, session)
        } catch is CancellationError {
            session.stop()
            await session.process.cleanup?.value
            throw CancellationError()
        }
    }

    func stop(id: UUID) async throws -> TerminalFrame {
        guard !closed else { throw TerminalAccessError.closed }
        guard let session = sessions[id] else { throw TerminalAccessError.missing }
        session.stop()
        await session.process.cleanup?.value
        guard !closed else { throw TerminalAccessError.closed }
        return frame(id, session)
    }

    func close() async {
        closed = true
        let pending = sessions.values.compactMap { session in
            session.stop()
            return session.process.cleanup
        }
        for cleanup in pending { await cleanup.value }
        sessions.removeAll()
    }

    /// Drain independently of model requests, even when the caller is idle.
    /// Cap each pass so a noisy command cannot monopolize cancellation or input.
    private func service(_ id: UUID) -> Duration? {
        guard !closed, let session = sessions[id], session.process.exitCode == nil else { return nil }
        do {
            let active = drain(session)
            // Only the child can produce PTY data before the first write.
            // Latch readiness even if a short-lived foreground group is missed.
            if session.starting && (active || session.process.hasForegroundGroup) {
                session.starting = false
                session.readTimer?.cancel()
            }
            if session.output.hasOutput { session.readTimer?.cancel() }
            try session.process.poll()
            if session.process.exitCode != nil {
                _ = drain(session)
                session.stop()
                return nil
            }
            if .now >= session.deadline {
                session.stop(timeout: true)
                return nil
            }
            if !session.input.isEmpty {
                let sent = try session.process.write(session.input)
                session.input.removeFirst(sent)
            }
            return active || !session.input.isEmpty ? .milliseconds(2) : .milliseconds(20)
        } catch {
            session.failed = true
            session.stop()
            return nil
        }
    }

    private func drain(_ session: Session) -> Bool {
        for index in 0..<8 {
            let n = session.process.read(&buffer)
            if n == 0 { return index > 0 }
            session.output.append(buffer.prefix(n))
        }
        return true
    }

    private func frame(_ id: UUID, _ session: Session) -> TerminalFrame {
        let (text, truncated) = session.output.take()
        let code = session.process.exitCode
        return TerminalFrame(id: id, text: text, running: code == nil, exitCode: code, truncated: truncated,
                             starting: code == nil && session.starting)
    }
}

extension HostTerminal: TerminalSessionControl {
    func retainedIDs() -> Set<UUID> { Set(sessions.keys) }
}

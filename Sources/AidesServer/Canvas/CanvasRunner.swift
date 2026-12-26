import AidesCore
import Darwin
import Foundation
import os

enum CanvasRunnerError: Error, Sendable {
    case unavailable, limit, failed
}

/// No shared script context survives a request. The session owner authorizes
/// the invocation and validates the returned frame against the current work.
enum CanvasRunner {
    private static let active = OSAllocatedUnfairLock(initialState: 0)

    enum Syntax: Sendable, Equatable {
        case valid, invalid, unavailable
    }

    /// A compile-only probe for structurally validated proposals. It receives
    /// no work state or source data beyond the script. Never fall back to
    /// evaluating JS in the host, even in an unsigned development build.
    static func checkSyntax(_ script: String) async -> Syntax {
        guard !script.isEmpty, script.utf8.count <= CanvasLimits.sourceBytes,
              !script.utf8.contains(0) else { return .unavailable }
        do {
            return try await exchange(checking: true, timeout: .milliseconds(500)) {
                Data(script.utf8)
            } decode: { reply in
                if reply == Data("+".utf8) { return .valid }
                if reply == Data("-".utf8) { return .invalid }
                return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    static func run(_ invocation: CanvasInvocation) async throws -> CanvasFrame {
        let timeout: Duration = invocation.event == nil ? .seconds(3) : .milliseconds(500)
        return try await exchange(checking: false, timeout: timeout,
                                  encode: invocation.encoded, decode: CanvasFrame.decode)
    }

    private static func exchange<Output: Sendable>(checking: Bool, timeout: Duration,
                                                   encode: () throws -> Data,
                                                   decode: (Data) throws -> Output) async throws -> Output {
        try Task.checkCancellation()
        try active.withLock { count in
            guard count < 4 else { throw CanvasRunnerError.limit }
            count += 1
        }
        defer { active.withLock { $0 -= 1 } }
        let payload = try encode()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        // Keep the process watchdog off Swift's cooperative executor. The
        // nonblocking loop checks cancellation, wall time and resident size
        // even if the helper never emits a byte or stops reading its pipe.
        return try await withTaskCancellationHandler {
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try calculate(payload, checking: checking, until: .now + timeout, cancelled: cancelled)
                    })
                }
            }
            try Task.checkCancellation()
            let output = try decode(data)
            try Task.checkCancellation()
            return output
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func calculate(_ payload: Data, checking: Bool, until deadline: ContinuousClock.Instant,
                                  cancelled: OSAllocatedUnfairLock<Bool>) throws -> Data {
        guard let identity = CanvasRunnerIdentity.installed else { throw CanvasRunnerError.unavailable }
        try identity.verifyFile()
        let feed = Pipe(), output = Pipe()
        let inputFD = feed.fileHandleForWriting.fileDescriptor
        let outputFD = output.fileHandleForReading.fileDescriptor
        guard fcntl(inputFD, F_SETFL, O_NONBLOCK) == 0, fcntl(inputFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(outputFD, F_SETFL, O_NONBLOCK) == 0 else { throw CanvasRunnerError.unavailable }
        let child = try launch(identity.path, checking: checking, input: feed.fileHandleForReading.fileDescriptor,
                               output: output.fileHandleForWriting.fileDescriptor)
        var reaped = false
        defer {
            if !reaped {
                kill(child, SIGKILL)
                while waitpid(child, nil, 0) < 0 && errno == EINTR {}
            }
            withExtendedLifetime((feed, output)) {}
        }
        try? feed.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try identity.verifySuspended(child)
        guard kill(child, SIGCONT) == 0 else { throw CanvasRunnerError.unavailable }

        var nextSample = ContinuousClock.now
        var missed = 0
        func check() throws {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw CanvasRunnerError.limit }
            if .now >= nextSample {
                var sample = proc_taskinfo()
                let size = Int32(MemoryLayout.size(ofValue: sample))
                let known = proc_pidinfo(child, PROC_PIDTASKINFO, 0, &sample, size) == size
                missed = known ? 0 : missed + 1
                guard missed < 6 else { throw CanvasRunnerError.unavailable }
                guard sample.pti_resident_size <= 96 << 20 else { throw CanvasRunnerError.limit }
                nextSample = .now + .milliseconds(10)
            }
        }

        func waitReady(_ fd: Int32, _ events: Int32) throws {
            var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
            while true {
                try check()
                let ready = poll(&descriptor, 1, 10)
                if ready > 0 { return }
                if ready < 0 && errno != EINTR { throw CanvasRunnerError.failed }
            }
        }

        // Only the signed helper's positive isolation handshake releases data.
        try waitReady(outputFD, POLLIN)
        var ready: UInt8 = 0
        let expected = checking ? UInt8(ascii: "?") : UInt8(ascii: "!")
        guard read(outputFD, &ready, 1) == 1, ready == expected else { throw CanvasRunnerError.unavailable }
        var offset = 0
        while offset < payload.count {
            try waitReady(inputFD, POLLOUT)
            let n = payload.withUnsafeBytes {
                write(inputFD, $0.baseAddress?.advanced(by: offset), $0.count - offset)
            }
            if n > 0 { offset += n }
            else if n == 0 || (errno != EAGAIN && errno != EINTR) { throw CanvasRunnerError.failed }
        }
        try feed.fileHandleForWriting.close()

        let outputLimit = checking ? 1 : CanvasLimits.outputBytes
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            try waitReady(outputFD, POLLIN)
            let n = read(outputFD, &buffer, buffer.count)
            if n == 0 { break }
            if n > 0 {
                guard bytes.count + n <= outputLimit else { throw CanvasRunnerError.limit }
                bytes.append(contentsOf: buffer.prefix(n))
            } else if errno != EAGAIN && errno != EINTR { throw CanvasRunnerError.failed }
        }
        while true {
            try check()
            var status: Int32 = 0
            let result = waitpid(child, &status, WNOHANG)
            if result == child {
                reaped = true
                guard status == 0 else { throw CanvasRunnerError.failed }
                return bytes
            }
            if result < 0 && errno != EINTR {
                if errno == ECHILD { reaped = true }
                throw CanvasRunnerError.failed
            }
            usleep(1_000)
        }
    }

    private static func launch(_ path: String, checking: Bool, input: Int32, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw CanvasRunnerError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw CanvasRunnerError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        let change: Int32
        if #available(macOS 26, *) { change = posix_spawn_file_actions_addchdir(&actions, "/") }
        else { change = posix_spawn_file_actions_addchdir_np(&actions, "/") }
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED)
        guard change == 0, posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              let argument = strdup("AidesCanvasRunner") else { throw CanvasRunnerError.unavailable }
        defer { free(argument) }
        let mode = checking ? strdup("--check-syntax") : nil
        guard !checking || mode != nil else { throw CanvasRunnerError.unavailable }
        defer { free(mode) }
        var args = [argument, mode, nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, &args, &environment) == 0 else {
            throw CanvasRunnerError.unavailable
        }
        return pid
    }
}

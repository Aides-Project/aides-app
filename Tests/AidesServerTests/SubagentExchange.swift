#if DEBUG && !canImport(MLX)
import AidesCore
import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

/// Each post-dispatch request gets its own disposable, private mailbox.
private final class OfflineSubagentSession: Sendable {
    enum Failure: Error { case invalidSession, invalidFile, expired }

    private final class Directory: Sendable {
        let fd: Int32

        init(_ path: String, parent: Directory? = nil) throws {
            if let parent, mkdirat(parent.fd, path, 0o700) != 0 { throw Failure.invalidFile }
            let handle = openat(parent?.fd ?? AT_FDCWD, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard handle >= 0 else { throw Failure.invalidFile }
            var info = stat()
            guard fstat(handle, &info) == 0, info.st_uid == getuid(), info.st_mode == (S_IFDIR | 0o700) else {
                close(handle)
                throw Failure.invalidFile
            }
            fd = handle
        }

        deinit { close(fd) }

        func publish(_ bytes: Data, as name: String) throws {
            let staging = UUID().uuidString
            let handle = openat(fd, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard handle >= 0 else { throw Failure.invalidFile }
            let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
            try file.write(contentsOf: bytes)
            try file.close()
            guard renameatx_np(fd, staging, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw Failure.invalidFile }
        }

        func read(_ name: String, limit: Int) throws -> String? {
            let handle = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if handle < 0 {
                guard errno == ENOENT else { throw Failure.invalidFile }
                return nil
            }
            let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(handle, &info) == 0, info.st_mode == (S_IFREG | 0o600), info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_size > 0, info.st_size <= limit,
                  let bytes = try file.read(upToCount: limit + 1), bytes.count == info.st_size,
                  !bytes.contains(0), let text = String(data: bytes, encoding: .utf8),
                  text.utf8.elementsEqual(bytes), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw Failure.invalidFile }
            return text
        }
    }

    struct Frame: Encodable {
        let name: String
        let requestSHA256: String
        let startNS: UInt64
        var finishNS: UInt64?
        var responseSHA256: String?
        var status: String?
    }

    private struct State {
        var frames = [Frame]()
        var waiting = 0
        var peak = 0
        var pause: ContinuousClock.Instant?
        var elapsed = Duration.zero
        var invalid = false
    }

    private let state = Mutex(State())
    private let root: Directory
    private let timeout: Int
    let question: String
    let grants: String
    let solo: Bool

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AIDES_SUBAGENT_ROOT"],
              path.wholeMatch(of: #/\/private\/tmp\/aides-subagents-[a-zA-Z0-9_-]{8,64}/#) != nil,
              env["TMPDIR"] == path + "/", env["AIDES_REAL_COMPONENTS"] == path + "/mirror",
              env["AIDES_ENABLE_MLX"] == "0", env["AIDES_SUBAGENT_HANDOFF"] == "synthetic",
              let seconds = Int(env["AIDES_SUBAGENT_TIMEOUT"] ?? ""), (1...600).contains(seconds),
              let grants = env["AIDES_SUBAGENT_GRANTS"], ["both", "tasks", "notes", "none"].contains(grants),
              let mode = env["AIDES_SUBAGENT_SOLO"], ["1", "0"].contains(mode)
        else { throw Failure.invalidSession }
        root = try Directory(path)
        guard let input = try root.read("question.txt", limit: 4096) else { throw Failure.invalidSession }
        question = input
        self.grants = grants
        solo = mode == "1"
        timeout = seconds
    }

    // Count the union of operator waits once. Timestamped transport intervals
    // use the real uptime clock, independent of this injected lookup clock.
    private func now() -> ContinuousClock.Instant {
        state.withLock { ($0.pause ?? .now) - $0.elapsed }
    }

    var clock: LookupClock {
        LookupClock(now: { self.now() }, sleep: { deadline in
            while self.now() < deadline { try await Task.sleep(for: .milliseconds(35)) }
        })
    }

    private func wait(in step: Directory) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            var info = stat()
            guard fstatat(root.fd, "cancel", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw Failure.expired
            }
            if let failure = try step.read("failure.txt", limit: 4) {
                guard failure == "fail" else { throw Failure.invalidFile }
                throw ModelExecutionError.unavailable
            }
            if let answer = try step.read("response.txt", limit: 65_536) { return answer }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.expired
    }

    func handoff(_ body: Data, progress: TaskProgressPage) async throws -> String {
        let digest = LocalImport.digest(body)
        let (index, name) = state.withLock { state in
            let index = state.frames.count
            let name = "step-\(index + 1)-" + UUID().uuidString
            state.frames.append(Frame(name: name, requestSHA256: digest, startNS: DispatchTime.now().uptimeNanoseconds))
            if state.waiting == 0 { state.pause = .now }
            state.waiting += 1
            state.peak = max(state.peak, state.waiting)
            return (index, name)
        }
        var status = "cancelled"
        var response: String?
        var directory: Directory?
        defer {
            state.withLock {
                $0.frames[index].finishNS = DispatchTime.now().uptimeNanoseconds
                $0.frames[index].responseSHA256 = response
                $0.frames[index].status = status
                $0.waiting -= 1
                if $0.waiting == 0, let start = $0.pause {
                    $0.elapsed += start.duration(to: .now)
                    $0.pause = nil
                }
            }
            do { try directory?.publish(Data(status.utf8), as: "finished.txt") }
            catch { state.withLock { $0.invalid = true } }
        }
        do {
            let step = try Directory(name, parent: root)
            directory = step
            try step.publish(AppJSON.encoder().encode(progress), as: "progress.json")
            try step.publish(body, as: "request.json")
            let text = try await wait(in: step)
            response = LocalImport.digest(Data(text.utf8))
            status = "ok"
            return text
        } catch ModelExecutionError.unavailable {
            status = "failed"
            throw ModelExecutionError.unavailable
        } catch let error as CancellationError { throw error }
        catch {
            state.withLock { $0.invalid = true }
            throw ModelExecutionError.unavailable
        }
    }

    struct Summary: Encodable {
        let taskID: UUID
        let status: WorkStatus
        let grants: String
        let solo: Bool
        let answer: String?
        let calls: [ModelCallRecord]
        let receipts: [SubagentFixture.Receipt]
        let events: [TaskProgress]
        let frames: [Frame]
        let peakInFlight: Int
    }

    func finish(_ report: SubagentFixture.Report) throws {
        let (frames, peak) = try state.withLock { state in
            guard state.waiting == 0, !state.invalid, !state.frames.isEmpty, report.calls.count == state.frames.count
            else { throw Failure.invalidSession }
            return (state.frames, state.peak)
        }
        let summary = Summary(taskID: report.taskID, status: report.status, grants: grants, solo: solo,
                              answer: report.answer, calls: report.calls, receipts: report.receipts, events: report.events,
                              frames: frames, peakInFlight: peak)
        try root.publish(AppJSON.encoder().encode(summary), as: "summary.json")
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_SUBAGENT_HANDOFF"] == "synthetic"))
struct SubagentExchange {
    @Test func handoff() async throws {
        let session = try OfflineSubagentSession()
        let report = try await SubagentFixture.observe(session.question, grants: session.grants,
            solo: session.solo, clock: session.clock) { body, progress in
            try await session.handoff(body, progress: progress)
        }
        try session.finish(report)
    }
}
#endif

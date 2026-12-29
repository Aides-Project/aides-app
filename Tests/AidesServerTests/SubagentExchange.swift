#if DEBUG && !canImport(MLX)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

/// Each post-dispatch request gets its own disposable, private mailbox.
final class OfflineSubagentSession: Sendable {
    enum Failure: Error { case invalidSession, invalidFile, expired, refusal }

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
        var responseFormat: String?
        var providerStatus: String?
        var incompleteReason: String?
        var inputTokens: Int?
        var outputTokens: Int?
        var reasoningTokens: Int?

        mutating func note(_ value: SubagentAPI.Reply) throws {
            responseSHA256 = LocalImport.digest(value.bytes)
            switch value {
            case .text: responseFormat = "text"
            case .json(let data):
                let receipt = try JSONDecoder().decode(SubagentAPI.Receipt.self, from: data)
                responseFormat = "json"
                providerStatus = receipt.providerStatus
                incompleteReason = receipt.incompleteReason
                inputTokens = receipt.usage?.input_tokens
                outputTokens = receipt.usage?.output_tokens
                reasoningTokens = receipt.usage?.output_tokens_details?.reasoning_tokens
            }
        }
    }

    private struct State {
        var frames = [Frame]()
        var waiting = 0
        var peak = 0
        var pause: ContinuousClock.Instant?
        var elapsed = Duration.zero
        var invalid = false
        var timedOut = false
    }

    private let state = Mutex(State())
    private let root: Directory
    private let timeout: Int
    let question: String
    let grants: String
    let solo: Bool
    let route: SubagentFixture.Route
    let realtime: Bool
    let noLookup: Bool
    let comparison: OfflineHomeComparison?
    let scope: OfflineComparisonScope?
    enum InputMode: String { case reviewRequired, sharedInput, legacyReplay }
    let inputMode: InputMode?

    static func start(home: Bool = false) throws -> OfflineSubagentSession? {
        do { return try OfflineSubagentSession(home: home) }
        catch is OfflineComparisonScope.Refusal { return nil } // Zero-frame diagnostic already published.
    }

    init(home: Bool = false) throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AIDES_SUBAGENT_ROOT"],
              path.wholeMatch(of: #/\/private\/tmp\/aides-subagents-[a-zA-Z0-9_-]{8,64}/#) != nil,
              env["TMPDIR"] == path + "/", home || env["AIDES_REAL_COMPONENTS"] == path + "/mirror",
              env["AIDES_ENABLE_MLX"] == "0", env["AIDES_SUBAGENT_HANDOFF"] == (home ? "home" : "synthetic"),
              let seconds = Int(env["AIDES_SUBAGENT_TIMEOUT"] ?? ""), (1...600).contains(seconds),
              let grants = env["AIDES_SUBAGENT_GRANTS"], ["both", "tasks", "notes", "none"].contains(grants),
              let billing = SubagentFixture.Route(rawValue: env["AIDES_SUBAGENT_ROUTE"] ?? "subscription"),
              let mode = env["AIDES_SUBAGENT_SOLO"], ["1", "0"].contains(mode)
        else { throw Failure.invalidSession }
        root = try Directory(path)
        let separate = env["AIDES_SUBAGENT_AUDIENCE"] == "3"
        let scoped = separate || env["AIDES_SUBAGENT_AUDIENCE"] == "2"
        let marker = env["AIDES_SUBAGENT_INPUT"]
        let choice = marker.flatMap(InputMode.init(rawValue:))
        guard marker == choice?.rawValue, !home || choice != .sharedInput else { throw Failure.invalidSession }
        inputMode = choice
        let copyFlag = env["AIDES_SUBAGENT_APPROVE_COPIES"]
        guard copyFlag == nil || (scoped && copyFlag == "1") else { throw Failure.invalidSession }
        let file = scoped ? "copy-review-draft.txt" : (choice == nil ? "question.txt" : "team-input.txt")
        guard let input = try root.read(file, limit: scoped ? 32_768 : 4096)
        else { throw Failure.invalidSession }
        self.grants = grants
        solo = mode == "1"
        route = billing
        realtime = env["AIDES_SUBAGENT_REALTIME"] == "1"
        noLookup = env["AIDES_SUBAGENT_NO_LOOKUP"] == "1"
        guard !noLookup || grants == "none" else { throw Failure.invalidSession }
        timeout = seconds
        var flags = ["noLookup": noLookup, "realtime": realtime]
        if home {
            guard billing == .subscription, !noLookup, grants == "none", !solo,
                  let team = env["AIDES_HOME_TEAM"], ["0", "1"].contains(team),
                  let first = try root.read("source-1.txt", limit: 4096),
                  let second = try root.read("source-2.txt", limit: 4096), first != second
            else { throw Failure.invalidSession }
            let withdrawal = env["AIDES_HOME_WITHDRAW"]
            if let withdrawal, team != "1" || !["S1", "S2"].contains(withdrawal) { throw Failure.invalidSession }
            comparison = .init(quotes: [first, second], team: team == "1", withdrawal: withdrawal)
            flags["home"] = true
            flags["team"] = team == "1"
            flags["withdrawS1"] = withdrawal == "S1"
            flags["withdrawS2"] = withdrawal == "S2"
        } else {
            comparison = nil
        }
        let team = home ? comparison?.team == true : mode == "0" && env["AIDES_SUBAGENT_NO_LOOKUP"] != "1"
        guard (choice != nil) == (team && !scoped) else { throw Failure.invalidSession }
        if let choice { flags[choice.rawValue] = true }
        if scoped {
            flags["scoped"] = true
            flags["approveCopies"] = copyFlag == "1"
        }
        if separate { flags["separate"] = true }
        try root.publish(AppJSON.encoder().encode(flags), as: "mode.json")
        try root.publish(Data("started".utf8), as: "started.txt")
        if scoped {
            guard !noLookup, grants == "none", !solo, comparison?.team != false,
                  let choices = try root.read("choices.json", limit: 2048) else { throw Failure.invalidSession }
            do {
                let approval = try OfflineComparisonScope(input, home: comparison, choices: choices,
                                                          separate: separate, approveCopies: copyFlag == "1")
                scope = approval
                question = approval.delivery.question(for: .answer)
                try root.publish(AppJSON.encoder().encode(approval.layout), as: "scope.json")
            } catch let issue as OfflineComparisonScope.Refusal {
                let result = Diagnostic(kind: issue.rawValue, status: nil, pairedReply: nil, dispatched: 0, frames: [])
                try root.publish(AppJSON.encoder().encode(result), as: "diagnostic.json")
                throw issue
            }
        } else {
            scope = nil
            question = input
        }
    }

    // Count the union of operator waits once. Timestamped transport intervals
    // use the real uptime clock, independent of this injected lookup clock.
    private func now() -> ContinuousClock.Instant {
        state.withLock { ($0.pause ?? .now) - $0.elapsed }
    }

    var clock: LookupClock {
        if realtime { return LookupClock() }
        return LookupClock(now: { self.now() }, sleep: { deadline in
            while self.now() < deadline { try await Task.sleep(for: .milliseconds(35)) }
        })
    }

    private func wait(in step: Directory, ready: @Sendable () -> Bool) async throws -> SubagentAPI.Reply {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            var info = stat()
            guard fstatat(root.fd, "cancel", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                  !state.withLock({ $0.timedOut }) else { throw CancellationError() }
            if !ready() {
                try await Task.sleep(for: .milliseconds(20))
                continue
            }
            if let refusal = try step.read("refusal.txt", limit: 6) {
                guard comparison != nil, refusal == "refuse" else { throw Failure.invalidFile }
                throw Failure.refusal
            }
            if let failure = try step.read("failure.txt", limit: 4) {
                guard failure == "fail" else { throw Failure.invalidFile }
                throw ModelExecutionError.unavailable
            }
            if let raw = try step.read("response.json", limit: ModelTransport.maximumResponseBytes) {
                guard route == .openai else { throw Failure.invalidFile }
                return .json(Data(raw.utf8))
            }
            if let answer = try step.read("response.txt", limit: 65_536) { return .text(answer) }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.expired
    }

    func handoff(_ body: Data, progress: TaskProgressPage,
                 published: @Sendable () async throws -> Void = {},
                 ready: @Sendable () -> Bool = { true }) async throws -> SubagentAPI.Reply {
        guard inputMode != .reviewRequired else {
            state.withLock { $0.invalid = true }
            throw Failure.invalidSession
        }
        do { try scope?.validate(body) }
        catch {
            state.withLock { $0.invalid = true }
            throw Failure.invalidSession
        }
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
        var directory: Directory?
        defer {
            state.withLock {
                $0.frames[index].finishNS = DispatchTime.now().uptimeNanoseconds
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
            try await published()
            let response = try await wait(in: step, ready: ready)
            // A response file may race the host timer. Never turn a late
            // write into a completed exchange after the receiver was stopped.
            try Task.checkCancellation()
            try state.withLock { try $0.frames[index].note(response) }
            status = "ok"
            return response
        } catch Failure.refusal {
            status = "refused"
            throw Failure.refusal
        } catch Failure.expired {
            state.withLock { $0.timedOut = true }
            status = "timeout"
            throw ModelExecutionError.unavailable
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
        let realtime: Bool
        let noLookup: Bool
        let scoped: Bool?
        let separate: Bool?
        let sharedInput: Bool?
        let legacyReplay: Bool?
        let route: SubagentFixture.Route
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

    // These outcomes must never produce a transport success receipt. Use
    // fixed codes, no question, answer, route, identity or error description.
    private struct Diagnostic: Encodable {
        let kind: String
        let status: WorkStatus?
        let pairedReply: Bool?
        let dispatched: Int
        let frames: [Frame]
    }

    func unavailableOriginal(_ issue: HomeSourceFailure) throws {
        guard comparison != nil, state.withLock({ $0.frames.isEmpty }) else { throw Failure.invalidSession }
        struct Refusal: Encodable {
            let kind = "sourceUnavailable"
            let source: String
            let stage: String
            let dispatched = 0
            let frames = [Frame]()
        }
        let row = Refusal(source: issue.source, stage: issue.stage.rawValue)
        try root.publish(AppJSON.encoder().encode(row), as: "diagnostic.json")
    }

    enum HomeRefusal: String {
        case scopedComparisonRequired
        case delegationDeclined, clarifyDelegation, cloudRangeReview, localProcessingOnly, privateAudience, planningScope, additionalSources, confirmationRejected
    }

    func refusedHomeRequest(_ reason: HomeRefusal) throws {
        guard let comparison, comparison.team || [.cloudRangeReview, .localProcessingOnly, .privateAudience, .confirmationRejected].contains(reason),
              state.withLock({ $0.frames.isEmpty && $0.waiting == 0 && !$0.invalid })
        else { throw Failure.invalidSession }
        let result = Diagnostic(kind: reason.rawValue, status: nil, pairedReply: nil, dispatched: 0, frames: [])
        try root.publish(AppJSON.encoder().encode(result), as: "diagnostic.json")
    }

    func rejected(_ issue: SubagentFixture.AdmissionFailure) throws {
        guard state.withLock({ $0.frames.isEmpty && !$0.invalid }) else { throw Failure.invalidSession }
        if issue == .sharedInputRequired && inputMode != .reviewRequired { throw Failure.invalidSession }
        if issue == .scopedInputRequired {
            // The fixture has already matched the precise host conflict and
            // verified an empty run ledger. Never export this for a replay.
            guard inputMode == .sharedInput, !SharedSubagentGrant.allowReplay, !solo, !noLookup,
                  comparison == nil, scope == nil, ComparisonDraft.inline(question) != nil
            else { throw Failure.invalidSession }
        }
        let result = Diagnostic(kind: issue.rawValue, status: nil, pairedReply: nil, dispatched: 0, frames: [])
        try root.publish(AppJSON.encoder().encode(result), as: "diagnostic.json")
    }

    func finishHome(_ report: OfflineHomeReport) throws {
        var result = report
        try state.withLock { state in
            guard comparison != nil, state.waiting == 0, !state.invalid,
                  state.frames.count == report.requestsSent else { throw Failure.invalidSession }
            result.frames = state.frames
            result.peakInFlight = state.peak
        }
        if result.frames.isEmpty || result.frames.contains(where: { $0.status == "timeout" }) {
            let kind = result.frames.isEmpty ? "noFrameStopped" : "operatorTimeout"
            let diagnostic = Diagnostic(kind: kind, status: result.status, pairedReply: result.answer != nil,
                                        dispatched: result.requestsSent, frames: result.frames)
            try root.publish(AppJSON.encoder().encode(diagnostic), as: "diagnostic.json")
        } else {
            try root.publish(AppJSON.encoder().encode(result), as: "summary.json")
        }
    }

    func finish(_ report: SubagentFixture.Report) throws {
        let (frames, peak) = try state.withLock { state in
            guard state.waiting == 0, !state.invalid, report.calls.count == state.frames.count
            else { throw Failure.invalidSession }
            return (state.frames, state.peak)
        }
        if frames.isEmpty || frames.contains(where: { $0.status == "timeout" }) {
            let kind: String
            if !frames.isEmpty { kind = "operatorTimeout" }
            else if report.status != .completed { kind = "noFrameStopped" }
            else {
                // ReplyStore commits host clarifications with a zero-call
                // trace. Exclude other host-only completions without reading text.
                let snapshot = report.snapshot
                let run = try #require(snapshot.runs.first { $0.id == report.taskID })
                let clarification = snapshot.context.traces[report.taskID]?.calls == 0 &&
                    run.editInquiry == nil && run.weeklySave == nil && run.handoffID == nil &&
                    snapshot.handoffs?.records.values.contains(where: { $0.sourceTaskID == report.taskID }) != true
                kind = clarification ? "noFrameClarification" : "noFrameReply"
            }
            let result = Diagnostic(kind: kind, status: report.status, pairedReply: report.answer != nil,
                                    dispatched: report.calls.count, frames: frames)
            try root.publish(AppJSON.encoder().encode(result), as: "diagnostic.json")
            return
        }
        let summary = Summary(realtime: realtime, noLookup: noLookup, scoped: scope == nil ? nil : true,
                              separate: scope?.delivery.separateChecks == true ? true : nil,
                              sharedInput: inputMode == .sharedInput ? true : nil,
                              legacyReplay: inputMode == .legacyReplay ? true : nil,
                              route: route, taskID: report.taskID,
                              status: report.status, grants: grants, solo: solo,
                              answer: report.answer, calls: report.calls, receipts: report.receipts, events: report.events,
                              frames: frames, peakInFlight: peak)
        try root.publish(AppJSON.encoder().encode(summary), as: "summary.json")
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled &&
    ProcessInfo.processInfo.environment["AIDES_SUBAGENT_HANDOFF"] == "synthetic"))
struct SubagentExchange {
    @Test func handoff() async throws {
        guard let session = try OfflineSubagentSession.start() else { return }
        if session.inputMode == .legacyReplay {
            try await SharedSubagentGrant.$allowReplay.withValue(true) { try await run(session) }
        } else {
            try await run(session)
        }
    }

    private func run(_ session: OfflineSubagentSession) async throws {
        do {
            let report = try await SubagentFixture.observe(session.question, grants: session.grants,
                solo: session.solo, clock: session.clock, billing: session.route,
                noLookup: session.noLookup, delivery: session.scope?.delivery,
                shareInput: session.inputMode == .sharedInput) { body, progress in
                try await session.handoff(body, progress: progress)
            }
            guard session.inputMode != .reviewRequired else { throw OfflineSubagentSession.Failure.invalidSession }
            try session.finish(report)
        } catch let issue as SubagentFixture.AdmissionFailure {
            try session.rejected(issue)
        }
    }
}
#endif

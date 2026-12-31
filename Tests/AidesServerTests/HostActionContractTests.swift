import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// No transport, account or model. Only the last test spawns a real shell,
/// with commands and input fixed here and an isolated home/working directory.
@Suite(.serialized)
struct HostActionContractTests {
    private let offer = AgentToolOffer(host: UUID(), account: "fixture", searchProvider: "offline", workspace: UUID())
    private let model = ModelProfile(name: "Fixture", kind: .mock, endpoint: "", model: "offline")

    private func claim() -> ClaimedReply {
        let run = Run(chatID: UUID(), input: Message("Fixture", role: .user), modelID: model.id)
        return .init(owner: .init(workspaceID: offer.workspace, taskID: run.id, attemptID: UUID()),
                     run: run, reviewModelID: nil)
    }

    private struct Offline: WebAccess {
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
    }

    private actor FaultyTerminal: TerminalAccess {
        enum Fault: Sendable { case missingReceipt, wrongHandle, oversized, impossibleState, withheld }
        let fault: Fault
        let id = UUID()
        private(set) var writes = 0
        private(set) var launches = 0

        init(_ fault: Fault = .missingReceipt) { self.fault = fault }

        func start(command: String) -> TerminalFrame {
            launches += 1
            return .init(id: id, text: "ready", running: true, exitCode: nil, truncated: false)
        }
        func write(id: UUID, input: String) throws -> TerminalFrame {
            writes += 1
            switch fault {
            case .missingReceipt: throw TerminalAccessError.failed
            case .wrongHandle:
                return .init(id: UUID(), text: "wrong", running: false, exitCode: 0, truncated: false)
            case .oversized:
                let text = String(repeating: "字", count: TerminalOutput.frameBytes / 3 + 1)
                return .init(id: id, text: text, running: true, exitCode: nil, truncated: false)
            case .impossibleState:
                return .init(id: id, text: "wrong", running: true, exitCode: 0, truncated: false)
            case .withheld:
                return .init(id: id, text: "passport=DEMO123", running: true, exitCode: nil, truncated: true)
            }
        }
        func read(id: UUID) -> TerminalFrame {
            .init(id: id, text: "writes=\(writes)", running: false, exitCode: 0, truncated: false)
        }
        func read(id: UUID, waitSeconds: Int) -> TerminalFrame { read(id: id) }
        func stop(id: UUID) throws -> TerminalFrame { throw TerminalAccessError.missing }
        func close() {}
    }

    @Test func parsedBytesAndAllEffectiveParametersBindTheOperation() throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        func digest(_ json: String) throws -> String {
            try AgentHostAction(json, access: access).fingerprint()
        }
        let start = #"{"action":"terminal_start_in","directory":"/fixture/café","command":"pwd","columns":86,"rows":28}"#
        let reordered = #"{"columns":86,"rows":28,"action":"terminal_start_in","command":"pwd","directory":"/fixture/caf\u00e9"}"#
        let expected = try digest(start)
        #expect(try digest(reordered) == expected)
        let native = ResponseFunctionCall(id: "fixture", name: "terminal_start_in",
            arguments: #"{"columns":86,"rows":28,"command":"pwd","directory":"/fixture/caf\u00e9"}"#)
        #expect(try AgentHostAction(native, access: access).fingerprint() == expected)
        for other in [start.replacing("86", with: "96"), start.replacing("28", with: "32"),
                      start.replacing("pwd", with: "pwd "), start.replacing("café", with: "cafe\u{301}")] {
            #expect(try digest(other) != expected)
        }
        let write = #"{"action":"terminal_write","session":"T123","input":"line\n"}"#
        let keys = try digest(write)
        for other in [write.replacing("T123", with: "T124"), write.replacing(#"\n"#, with: #"\\n"#),
                      write.replacing(#"\n"#, with: #"\u0003"#)] {
            #expect(try digest(other) != keys)
        }
        let read = #"{"action":"terminal_read","session":"T123"}"#
        let poll = try digest(read)
        #expect(try digest(#"{"action":"terminal_read","session":"T123","waitSeconds":null}"#) == poll)
        #expect(try digest(#"{"action":"terminal_read","session":"T123","waitSeconds":5}"#) != poll)
        let tail = #"{"action":"terminal_scrollback","session":"T123","offset":null}"#
        let last = try digest(tail)
        #expect(try digest(tail.replacing("null", with: "0")) != last)
        for bad in ["T0", "T01", "T+1", "T-1", "t1", "T１", "T1 ", "T1\n", "T12345678901234567890123"] {
            #expect((try? digest(write.replacing("T123", with: bad))) == nil)
        }
        #expect((try? digest(start.replacing("pwd", with: "   "))) == nil)
    }

    @Test func authorizedOperationsCannotMoveToAnotherGrantOrAnotherTargetsCursor() async throws {
        let full = try #require(AgentToolAccess(ordinary: offer))
        let web = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: false)))
        let terminal = FaultyTerminal()
        var turn = AgentToolSession(access: web, web: Offline(), terminal: terminal)
        let start = try AgentHostAction(#"{"action":"terminal_start","command":"pwd"}"#, access: full)
        #expect(!turn.canRun(start))
        let rejected = try await turn.execute(start, local: true, authorize: {})
        #expect(rejected.error != nil)
        #expect(await terminal.launches == 0)
        let page = #"{"action":"open_url","url":"https://example.org/café","offset":42}"#
        let accepted = try AgentHostAction(page, access: web)
        let changed = try AgentHostAction(page.replacing("café", with: "cafe\u{301}"), access: web)
        turn.continuations[accepted.value] = 42
        #expect(turn.canRun(accepted) && !turn.canRun(changed))
    }

    @Test func stopAndWriteHaveDistinctSingleUsePromptsOnTheOriginalAttempt() throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        let owner = claim()
        var turn = AgentToolSession(access: access, web: Offline(), terminal: FaultyTerminal())
        turn.live["T123"] = UUID()
        let write = try AgentHostAction(#"{"action":"terminal_write","session":"T123","input":"\u0003"}"#, access: access)
        let stop = try AgentHostAction(#"{"action":"terminal_stop","session":"T123"}"#, access: access)
        let read = try AgentHostAction(#"{"action":"terminal_read","session":"T123","waitSeconds":1}"#, access: access)
        #expect(turn.canRun(write) && turn.canRun(stop) && turn.canRun(read))
        let prompt = try #require(turn.review(write, claim: owner, model: model))
        let next = try #require(turn.review(stop, claim: owner, model: model))
        #expect(prompt.id != next.id && prompt.attempt == owner.owner.attemptID && prompt.value == "\u{3}")
        #expect(next.action == "terminal_stop" && next.session == "T123" && next.value == "T123")
        #expect(next.task == owner.run.id && next.attempt == owner.owner.attemptID && next.modelID == model.id)
        #expect(turn.review(read, claim: owner, model: model) == nil)
        turn.declined = .stop
        #expect(!turn.canRun(write) && !turn.canRun(read) && turn.functions().isEmpty)
    }

    @Test func readResultUsesActualGapBeyondTwentyFourExactlyOnce() async throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        var turn = AgentToolSession(access: access, web: Offline(), terminal: FaultyTerminal())
        let request = try AgentHostAction(#"{"action":"read_result","step":25}"#, access: access)
        #expect(access.stepLimit == nil && !turn.canRun(request))
        turn.receipts = Array(repeating: .init(action: "open_url"), count: 25)
        turn.receipts[24].offset = 26
        turn.receipts[24].omittedUTF8 = [27, 30]
        turn.originals[25] = "A雪B"
        #expect(turn.canRun(request))
        let receipt = try await turn.execute(request, local: true, authorize: {})
        #expect(receipt.text == "雪" && receipt.offset == 27 && receipt.gapOf == 25)
        #expect(!turn.canRun(request))
        #expect(!turn.functions().contains { $0["name"]?.stringValue == "read_result" })
    }

    @Test func aRevokedCallbackCannotBecomeAnOrdinaryToolError() async throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        let terminal = FaultyTerminal()
        var turn = AgentToolSession(access: access, web: Offline(), terminal: terminal)
        let start = try AgentHostAction(#"{"action":"terminal_start","command":"pwd"}"#, access: access)
        await #expect(throws: TerminalAccessError.closed) {
            try await turn.execute(start, local: true) { throw TerminalAccessError.closed }
        }
        #expect(await terminal.launches == 0)
        _ = try await turn.execute(start, local: true, authorize: {})
        let write = try AgentHostAction(#"{"action":"terminal_write","session":"T1","input":"line\n"}"#, access: access)
        await #expect(throws: TerminalAccessError.closed) {
            try await turn.execute(write, local: true) { throw TerminalAccessError.closed }
        }
        #expect(await terminal.writes == 0)
    }

    @Test func aMissingOrInvalidWriteReceiptAllowsReadbackButNeverRepeatsTheEffect() async throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        let start = try AgentHostAction(#"{"action":"terminal_start","command":"pwd"}"#, access: access)
        let write = try AgentHostAction(#"{"action":"terminal_write","session":"T1","input":"line\n"}"#, access: access)
        let read = try AgentHostAction(#"{"action":"terminal_read","session":"T1","waitSeconds":1}"#, access: access)
        for fault in [FaultyTerminal.Fault.missingReceipt, .wrongHandle, .oversized, .impossibleState] {
            let terminal = FaultyTerminal(fault)
            var turn = AgentToolSession(access: access, web: Offline(), terminal: terminal)
            _ = try await turn.execute(start, local: true, authorize: {})
            let lost = try await turn.execute(write, local: true, authorize: {})
            #expect(lost.outcomeUnknown == true && lost.text == nil && lost.exitCode == nil)
            #expect(turn.canRun(read) && !turn.canRun(write) && !turn.canRun(start))
            #expect(turn.functions().compactMap { $0["name"]?.stringValue } == ["terminal_read"])
            let retry = try await turn.execute(write, local: true, authorize: {})
            #expect(retry.error != nil && retry.text == nil)
            let verified = try await turn.execute(read, local: true, authorize: {})
            #expect(verified.text == "writes=1" && verified.exitCode == 0 && verified.waitSeconds == 1)
            #expect(await terminal.writes == 1)
            #expect(!turn.canRun(start))
        }
    }

    @Test func withholdingTheFirstFrameDoesNotAllowDisclosingAnotherSlice() async throws {
        let access = try #require(AgentToolAccess(ordinary: offer))
        let terminal = FaultyTerminal(.withheld)
        var turn = AgentToolSession(access: access, web: Offline(), terminal: terminal)
        let start = try AgentHostAction(#"{"action":"terminal_start","command":"pwd"}"#, access: access)
        let write = try AgentHostAction(#"{"action":"terminal_write","session":"T1","input":"line\n"}"#, access: access)
        let read = try AgentHostAction(#"{"action":"terminal_read","session":"T1"}"#, access: access)
        _ = try await turn.execute(start, local: false, authorize: {})
        let first = try await turn.execute(write, local: false, authorize: {})
        #expect(first.outcomeUnknown == true && first.text == nil && first.error != nil)
        let second = try await turn.execute(read, local: false, authorize: {})
        #expect(second.text == nil && second.error != nil)
        #expect(await terminal.writes == 1)
    }

    @Test func realFailureCorrectionAndReadbackPastTwentyFourActions() async throws {
        try await HostTerminalTests().isolated(timeout: .seconds(30)) { terminal, root in
            let access = try #require(AgentToolAccess(ordinary: offer))
            var turn = AgentToolSession(access: access, web: Offline(), terminal: terminal)
            let owner = claim()
            var approvals = Set<UUID>()
            func step(_ spec: [String: CJ]) async throws -> AgentToolReceipt {
                let action = try AgentHostAction(SubagentProtocol.json(spec), access: access)
                try #require(turn.canRun(action))
                if action.hasSideEffect {
                    let prompt = try #require(turn.review(action, claim: owner, model: model))
                    try #require(approvals.insert(prompt.id).inserted)
                    #expect(prompt.attempt == owner.owner.attemptID)
                }
                let result = try await turn.execute(action, local: true, authorize: {})
                try #require(result.error == nil && result.outcomeUnknown == nil && result.remainingSteps == nil)
                turn.receipts.append(result)
                return result
            }
            func run(_ command: String) async throws -> AgentToolReceipt {
                var result = try await step(["action": .string("terminal_start_in"), "directory": .string(root.path),
                                             "columns": .number(95), "rows": .number(30), "command": .string(command)])
                let session = try #require(result.session)
                #expect(result.directory == root.path && result.columns == 95 && result.rows == 30)
                var output = result.text ?? ""
                while result.running == true || result.truncated == true {
                    result = try await step(["action": .string("terminal_read"), "session": .string(session),
                                             "waitSeconds": .number(1)])
                    output += result.text ?? ""
                }
                result.text = output
                return result
            }
            let failed = try await run("printf 'draft' > state.txt; exit 17")
            try #require(failed.exitCode == 17)
            let partial = try await run("cat state.txt")
            try #require(partial.exitCode == 0 && partial.text == "draft")
            let corrected = try await run("printf 'verified' > state.txt")
            try #require(corrected.exitCode == 0)
            let log = (0..<12_000).map { "日志 \($0) 🌱\n" }.joined()
            try Data(log.utf8).write(to: root.appending(path: "fixture.log"))
            let report = try await run("cat state.txt fixture.log; printf 'end'")
            try #require(report.exitCode == 0 && report.text?.hasPrefix("verified") == true)
            let exact = report.text == "verified" + log + "end"
            try #require(exact)
            #expect(approvals.count == 4 && turn.receipts.count > 24)
            let alias = try #require(report.session)
            let tail = try await step(["action": .string("terminal_scrollback"), "session": .string(alias),
                                       "offset": .null])
            #expect(tail.text?.hasSuffix("end") == true && tail.retainedEndOffset == log.utf8.count + 11)
            #expect(try tail.fingerprint() != report.fingerprint())
            let other = AgentToolSession(access: access, web: Offline(), terminal: terminal)
            let read = try AgentHostAction(#"{"action":"terminal_scrollback","session":"T4","offset":null}"#, access: access)
            #expect(!other.canRun(read))
        }
    }
}

#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// All real commands and input below are fixed here. The external
/// free-form replay test is intentionally a separate, inert transport.
struct AgentTerminalControlTests {
    private struct NoWeb: WebAccess {
        func search(query: String) throws -> [WebHit] { throw WebAccessError.denied }
        func open(url: String, offset: Int) throws -> WebPage { throw WebAccessError.denied }
    }

    private func launch(_ root: URL, extended: Bool, access: AgentToolAccess) throws -> AgentHostAction {
        let command = "exec /bin/sleep 15"
        let spec: [String: Any] = extended
            ? ["action":"terminal_start_in", "directory":root.path, "command":command, "columns":86, "rows":28]
            : ["action":"terminal_start", "command":command]
        return try AgentHostAction(String(decoding: JSONSerialization.data(withJSONObject: spec), as: UTF8.self),
                                   access: access)
    }

    @Test(arguments: [false, true])
    func lossOfApprovalInterruptsTheOriginalLaunch(_ extended: Bool) async throws {
        try await HostTerminalTests().isolated { terminal, root in
            let offer = AgentToolOffer(host: UUID(), account: "test", searchProvider: "Mwmbl", workspace: UUID())
            let access = try #require(AgentToolAccess(ordinary: offer))
            var turn = AgentToolSession(access: access, web: NoWeb(), terminal: terminal)
            let action = try launch(root, extended: extended, access: access)
            try #require(turn.canRun(action))
            try await TerminalProcess.$hideForegroundGroup.withValue(true) {
                do {
                    _ = try await turn.execute(action, local: true) {
                        // The pre-spawn check succeeds. Lose approval while
                        // the child is live but the controller is unobserved.
                        if !(await terminal.retainedIDs()).isEmpty {
                            throw ApprovalExpired(TerminalAccessError.closed)
                        }
                    }
                    Issue.record("An unapproved launch must not return a live handle.")
                } catch is ApprovalExpired {}
            }
            #expect(turn.live.isEmpty && turn.starting.isEmpty && turn.retained.isEmpty)
            let ids = await terminal.retainedIDs()
            try #require(ids.count == 1)
            let id = try #require(ids.first)
            let stopped = try await terminal.read(id: id)
            #expect(!stopped.running && stopped.exitCode != nil && stopped.exitCode != 124)
        }
    }

    @Test func quietLaunchCanOnlyBeReadOrStoppedUntilReady() async throws {
        try await HostTerminalTests().isolated { terminal, root in
            let offer = AgentToolOffer(host: UUID(), account: "test", searchProvider: "Mwmbl", workspace: UUID())
            let access = try #require(AgentToolAccess(ordinary: offer))
            var turn = AgentToolSession(access: access, web: NoWeb(), terminal: terminal)
            let start = try launch(root, extended: false, access: access)
            let clock = ContinuousClock.now
            let receipt = try await TerminalProcess.$hideForegroundGroup.withValue(true) {
                try await turn.execute(start, local: true, authorize: {})
            }
            #expect(clock.duration(to: .now) < .seconds(6))
            try #require(receipt.starting == true && receipt.running == true && receipt.session == "T1")
            #expect(receipt.error == nil && receipt.exitCode == nil && receipt.awaitingInput == nil)
            turn.receipts.append(receipt)
            let input = try turn.input("Synthetic", origin: UUID(), local: true)
            #expect(input.applicationInstructions.contains("Starting: T1"))
            let names = Set(turn.functions().compactMap { $0["name"]?.stringValue })
            for name in ["terminal_start", "terminal_start_in", "terminal_write", "terminal_resize"] {
                #expect(!names.contains(name) && !input.applicationInstructions.contains(name))
            }
            #expect(names.contains("terminal_read") && names.contains("terminal_stop"))
            let write = try AgentHostAction(#"{"action":"terminal_write","session":"T1","input":"no"}"#, access: access)
            let resize = try AgentHostAction(#"{"action":"terminal_resize","session":"T1","columns":80,"rows":24}"#, access: access)
            let stop = try AgentHostAction(#"{"action":"terminal_stop","session":"T1"}"#, access: access)
            #expect(!turn.canRun(start) && !turn.canRun(write) && !turn.canRun(resize) && turn.canRun(stop))
            let stopped = try await turn.execute(stop, local: true, authorize: {})
            #expect(stopped.session == "T1" && stopped.running == false && stopped.starting == nil)
            #expect(turn.starting.isEmpty && turn.live.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY"] == "fixed"))
    func literalDirectoryResizeAndScrollAfterExit() async throws {
        try await HostTerminalTests().isolated(timeout: .seconds(30)) { terminal, root in
            let sub = root.appending(path: "unit $literal")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            let offer = AgentToolOffer(host: UUID(), account: "test", searchProvider: "", workspace: UUID())
            let grant = AgentToolGrant(offer: offer, web: false, terminal: true, terminalVersion: 2)
            let access = try #require(AgentToolAccess(grant: grant))
            var turn = AgentToolSession(access: access, web: NoWeb(), terminal: terminal)
            let command = #"stty -echo; pwd; stty size; IFS= read -r line; printf '%08000d\n' 0; stty size; printf 'FINISH\n'"#
            let spec: [String: Any] = ["action":"terminal_start_in", "directory":sub.path,
                                       "command":command, "columns":86, "rows":28]
            let start = String(decoding: try JSONSerialization.data(withJSONObject: spec), as: UTF8.self)
            func perform(_ text: String, _ session: inout AgentToolSession) async throws -> AgentToolReceipt {
                let action = try AgentHostAction(text, access: access)
                try #require(session.canRun(action))
                let receipt = try await session.execute(action, local: true, authorize: {})
                try #require(receipt.error == nil)
                session.receipts.append(receipt)
                return receipt
            }
            let resize = #"{"action":"terminal_resize","session":"T1","columns":120,"rows":36}"#
            let tail = #"{"action":"terminal_scrollback","session":"T1","offset":null}"#
            let more = #"{"action":"terminal_read","session":"T1","waitSeconds":1}"#
            let view = try AgentHostAction(tail, access: access)
            #expect(!turn.canRun(view))
            var page = try await perform(start, &turn)
            var first = page.text ?? ""
            for _ in 0..<4 where !first.contains("28 86\n") {
                page = try await perform(more, &turn)
                first += page.text ?? ""
            }
            try #require(first.contains(sub.path) && first.contains("28 86\n"))
            let changed = try await perform(resize, &turn)
            #expect(changed.columns == 120 && changed.rows == 36 && changed.session == "T1")
            page = try await perform(#"{"action":"terminal_write","session":"T1","input":"continue\n"}"#, &turn)
            for _ in 0..<6 where page.running == true {
                page = try await perform(more, &turn)
            }
            try #require(page.exitCode == 0)
            let stale = try AgentHostAction(resize, access: access)
            #expect(!turn.canRun(stale))
            let last = try await perform(tail, &turn)
            #expect(last.text?.contains("36 120\nFINISH\n") == true)
            #expect(last.offset ?? 0 > 0)
            #expect(last.endOffsetExclusive == last.retainedEndOffset && last.nextOffset == nil)
            let firstPage = try await perform(tail.replacing("null", with: "0"), &turn)
            let cursor = try #require(firstPage.nextOffset)
            let forged = try AgentHostAction(tail.replacing("null", with: "13"), access: access)
            #expect(!turn.canRun(forged))
            let second = try await perform(tail.replacing("null", with: String(cursor)), &turn)
            #expect(firstPage.text?.hasPrefix(first) == true)
            #expect(second.offset == cursor && second.nextOffset == nil)
            #expect(second.text?.hasSuffix("FINISH\n") == true)
            let other = AgentToolSession(access: access, web: NoWeb(), terminal: terminal)
            #expect(!other.canRun(view))
        }
    }
}
#endif

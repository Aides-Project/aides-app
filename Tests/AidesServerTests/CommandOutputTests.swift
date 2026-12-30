import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CommandOutputTests {
    @Test func mixedRunStillProjectsItsIndependentOperationAfterReconnect() throws {
        let input = Message("Update and check", role: .user)
        let chat = UUID()
        var run = Run(chatID: chat, input: input, modelID: nil, operationSeal: "check-seal")
        run.editSeal = "edit-seal"
        run.status = .completed
        let event = TaskProgress(workspaceID: UUID(), taskID: run.id, chatID: chat, originMessageID: input.id,
                                 attemptID: UUID(), sequence: 6, status: .completed, phase: .completed,
                                 verified: 2, missing: 0, date: .now)
        let summary = try #require(run.summary().projected(for: event))
        let bytes = try JSONEncoder().encode(summary)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("-seal"))
        let history = try JSONDecoder().decode(RunSummary.self, from: bytes)
        #expect(history.hasOperations == true && history.projectEditReview == false)
        #expect(history.hasOperationDetails == true)
        var editOnly = Run(chatID: chat, input: input, modelID: nil)
        editOnly.editSeal = "edit-seal"
        #expect(editOnly.summary().hasOperationDetails == nil)
    }

    @Test func redactBeforeTruncatingAndNeverReplayControls() {
        let lines = ["first", "token=private", "Authorization: Bearer foo", "ghp_short", "/Users/name/secret",
                     "C:\\Users\\name", "\u{1b}]8;;https://example.invalid\u{7}link", "\u{202e}bad",
                     "secret\tfield", "abc\u{9b}31m", "密码：abc", "last"]
        let filtered = CommandSnippet(Data(lines.joined(separator: "\n").utf8))
        #expect(filtered.text == "first\nlast")
        #expect(filtered.redacted && !filtered.truncated)
        #expect(CommandSnippet(Data([0xff])).text.isEmpty)
        #expect(CommandSnippet(Data("-----BEGIN RSA PRIVATE KEY-----\nshort\n".utf8)).text.isEmpty)
        let large = CommandSnippet(Data((String(repeating: "你好\n", count: 1500) + "token=abc").utf8))
        #expect(large.text.utf8.count <= 4096 && large.truncated && !large.text.contains("abc"))
    }

    @Test func ordinaryLabelsAreNotCredentialValues() {
        let publicLines = ["monkey", "hockey scores", "author", "token", "key", "用户", "姓名", "display name"]
        let text = publicLines.joined(separator: "\n")
        let snippet = CommandSnippet(Data(text.utf8))
        #expect(snippet.text == text)
        #expect(!snippet.redacted && !snippet.truncated)
        let sensitive = ["token short", "api-token.txt", "API_KEY=short", "--key abc", "姓名 王小平",
                         "姓名张三", "passport Q92314", "用户：甲", "123-45-6789", "ghp_short",
                         "ABCDEFGHIJKLMNOPQRSTUVWXYZ", "private_key.pem", "uid 504", "a/b"]
        for row in sensitive {
            let value = CommandSnippet(Data(row.utf8))
            #expect(value.redacted && value.text.isEmpty)
        }
        let split = CommandSnippet(Data("first\r\nAuthorization: Bearer\r\nsmall\r\ntoken=\r\nother\r\nlast".utf8))
        #expect(split.text == "first\nlast" && split.redacted)
    }

    @Test func twoStreamsHaveOneUnambiguousReceipt() {
        let output = Data("abc".utf8)
        #expect(CommandOutputCache.digest(output, standardError: nil) == LocalImport.digest(output))
        #expect(CommandOutputCache.digest(output, standardError: Data()) !=
                CommandOutputCache.digest(Data("a".utf8), standardError: Data("bc".utf8)))
        let task = UUID(), command = UUID(), cache = CommandOutputCache()
        cache.record(task: task, operation: command, fingerprint: "ok", program: .macCheck, started: .now,
                     outcome: .exited, code: 1, output: output,
                     standardError: Data((String(repeating: "failure\n", count: 600) + "token=secret").utf8))
        let row = cache.read(command, task: task, fingerprint: "ok", now: .now)
        #expect(row?.display.truncated == true)
        #expect(row?.display.output == "abc")
        #expect(row?.display.standardError?.contains("failure") == true)
        #expect(row?.display.standardError?.contains("secret") == false)
    }

    @Test func expiredOrSubstitutedReferencesGiveNoAccess() throws {
        let cache = CommandOutputCache()
        let task = UUID(), command = UUID()
        cache.record(task: task, operation: command, fingerprint: "one", program: .macCheck, started: .now,
                     outcome: .timedOut, output: Data("unfinished".utf8))
        let row = try #require(cache.read(command, task: task, fingerprint: "one", now: .now))
        #expect(row.display.outcome == .timedOut && row.display.output.isEmpty && row.display.junit == nil)
        #expect(cache.read(command, task: UUID(), fingerprint: "one", now: .now) == nil)
        #expect(cache.read(command, task: task, fingerprint: "two", now: .now) == nil)
        #expect(cache.read(command, task: task, fingerprint: "one", now: row.display.expiresAt) == nil)
        #expect(cache.read(command, task: task, fingerprint: "one", now: .now) == nil)
    }

    @Test func realApprovedCheckIsAvailableOnlyThroughAnAuthorizedDisplayRead() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let original = try #require(await service.store.snapshot().chatState.projects.first?.checkBinding)
        let source = """
            printf 'clean-marker\\n'
            printf 'from-stderr\\n' >&2
            printf 'TOKEN=sensitive\\n/Users/private/path\\n'
            exit 2
            """
        try Data(source.utf8).write(to: f.folder.appending(path: "check.sh"))
        let choice = ProjectFolderChoice(project: f.project.id, area: try #require(f.project.areaID), device: f.owner,
             folder: f.folder, platform: .trustedMac, canReport: false, previous: original.id)
        let ticket = try choice.stage(in: service.host.directory)
        let app = try await service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: nil)
        let input = NewMessage(text: "Run check.sh", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                               registry: ComponentRegistry(workspace: service.host.directory)).run()
        }
        #expect(await execute(claim) == .waiting)
        let task = claim.run.id
        let detail = try await service.operationDetails(task, device: f.peer)
        let pending = try #require(detail.entries.first(where: { $0.action == .validate && $0.status == .pending }))
        let display = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .display)
        let copy = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .copy)
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: display, device: f.owner) }
        _ = try await service.decide(task, input: .init(id: pending.id, fingerprint: pending.fingerprint,
            sequence: pending.sequence, approve: true), device: f.peer)
        let next = try #require(try await service.store.claimQueuedReply())
        #expect(await execute(next) == .completed)
        let summary = try await service.operationDetails(task, device: f.owner, summaryOnly: true)
        let plan = try #require(summary.plan)
        #expect(summary.entries.isEmpty && plan.steps.first(where: { $0.id == pending.id })?.exitCode == 2)
        let current = CommandReadContext(workspaceID: plan.workspaceID, origin: plan.originMessageID,
                                         attemptID: plan.attemptID, sequence: plan.sequence)
        let readSummary = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .summary,
                                                context: current)
        let badge = try #require(try await service.commandDisplays(task, request: readSummary, device: f.peer).first)
        #expect(badge.output.isEmpty && badge.standardError == nil && badge.exitCode == 2)
        let capture = try #require(badge.captureID)
        let explicit = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .display,
                                             captureID: capture, context: current)
        let row = try #require(try await service.commandDisplays(task, request: explicit, device: f.owner).first)
        #expect(row.captureID == capture && row.id == pending.id)
        for invalid in [
            CommandReadContext(workspaceID: plan.workspaceID, origin: plan.originMessageID,
                               attemptID: UUID(), sequence: plan.sequence),
            CommandReadContext(workspaceID: plan.workspaceID, origin: plan.originMessageID,
                               attemptID: plan.attemptID, sequence: plan.sequence - 1),
            CommandReadContext(workspaceID: UUID(), origin: plan.originMessageID,
                               attemptID: plan.attemptID, sequence: plan.sequence)
        ] {
            let stale = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .display,
                                              captureID: capture, context: invalid)
            await #expect(throws: (any Error).self) {
                try await service.commandDisplays(task, request: stale, device: f.peer)
            }
        }
        let other = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .copy,
                                          captureID: UUID(), context: current)
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: other, device: f.peer) }
        #expect(row.exitCode == 2 && row.redacted && row.standardError?.contains("from-stderr") == true)
        #expect(row.output.contains("clean-marker") && !row.output.contains("from-stderr"))
        #expect(!row.output.contains("sensitive") && !row.output.contains("/Users"))
        #expect(row.junit?.status == .missing)
        #expect(try await service.commandDisplays(task, request: copy, device: f.peer).first?.output == row.output)
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: copy, device: UUID()) }
        await #expect(throws: (any Error).self) {
            try await service.commandDisplays(task, request: .init(chatID: UUID(), operationID: pending.id, purpose: .copy),
                                              device: f.owner)
        }
        let state = await service.store.snapshot()
        let snapshot = try state.workspaceSnapshot()
        let rows = try state.workspaceRows()
        for data in [snapshot] + Array(rows.values) {
            #expect(!String(decoding: data, as: UTF8.self).contains("clean-marker"))
        }
        let book = try await service.store.inspect { state, tx in try TaskLedger(tx).operations(claim.run, in: state) }
        let request = try #require(state.context.requests[claim.run.id])
        let authority = try #require(request.projectWork)
        #expect(try !book.observation(for: authority, updates: request.steering).contains("clean-marker"))
        #expect(!String(decoding: try AppJSON.encoder().encode(book), as: UTF8.self).contains("clean-marker"))
        let reopened = try await AidesService(host: service.host)
        await #expect(throws: (any Error).self) { try await reopened.commandDisplays(task, request: display, device: f.owner) }
        let reopenedDetails = try await reopened.operationDetails(task, device: f.peer, summaryOnly: true)
        #expect(reopenedDetails.plan?.steps.first(where: { $0.id == pending.id })?.exitCode == 2)
        _ = try await service.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: copy, device: f.peer) }
    }
}

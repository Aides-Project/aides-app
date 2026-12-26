import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct JUnitReceiptTests {
    @Test func onlyTheApprovedChecksOwnOutputCanSupplyCases() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let original = try #require(await service.store.snapshot().chatState.projects.first?.checkBinding)
        // This executable fixture evaluates two assertions and skips one. The
        // expected failure is emitted as XML, not synthesized from exit code 1.
        let source = """
            printf '<testsuite tests="3" failures="1" skipped="1">\\n'
            if test 4 -eq $((2+2)); then printf '<testcase name="sum"/>\\n'; fi
            printf '<testcase name="declined"><skipped/></testcase>\\n'
            code=0
            if ! test 5 -eq $((2+2)); then
                printf '<testcase name="receiptCase" line="19"><failure>token=hidden</failure></testcase>\\n'
                code=1
            fi
            printf '</testsuite>\\n'
            exit "$code"
            """
        try Data(source.utf8).write(to: f.folder.appending(path: "check.sh"))
        let choice = ProjectFolderChoice(project: f.project.id, area: try #require(f.project.areaID), device: f.owner,
            folder: f.folder, platform: .trustedMac, canReport: false, previous: original.id)
        let ticket = try choice.stage(in: service.host.directory)
        let app = try await service.setFolder(f.project.id, change: .init(ticket: ticket), device: f.owner)
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true)
        let input = NewMessage(text: "Run check.sh", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                               registry: ComponentRegistry(workspace: service.host.directory)).run()
        }
        let initial = try #require(try await service.store.claimQueuedReply())
        let task = initial.run.id
        #expect(await execute(initial) == .waiting)
        let details = try await service.operationDetails(task, device: f.peer)
        let pending = try #require(details.entries.first(where: { $0.action == .validate && $0.status == .pending }))
        let request = CommandDisplayRequest(chatID: f.chat.id, operationID: pending.id, purpose: .display)
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: request, device: f.owner) }
        _ = try await service.decide(task, input: .init(id: pending.id, fingerprint: pending.fingerprint,
            sequence: pending.sequence, approve: true), device: f.peer)
        let next = try #require(try await service.store.claimQueuedReply())
        #expect(await execute(next) == .completed)
        let row = try #require(try await service.commandDisplays(task, request: request, device: f.peer).first)
        let report = try #require(row.junit)
        #expect(row.id == pending.id && row.exitCode == 1 && report.status == .complete)
        #expect(report.passed == 1 && report.skipped == 1 && report.failed == 1)
        #expect(report.failures.first?.id == 3 && report.failures.first?.sourceLine == 19)
        let wire = String(decoding: try AppJSON.encoder().encode(row), as: UTF8.self)
        #expect(!wire.contains("receiptCase") && !wire.contains("token=hidden"))
        let state = await service.store.snapshot()
        let snapshot = try state.workspaceSnapshot()
        let rows = try state.workspaceRows()
        for data in [snapshot] + Array(rows.values) {
            #expect(!String(decoding: data, as: UTF8.self).contains("receiptCase"))
        }

        // Same task, operation, policy fingerprint and exit code, different
        // report bytes. The ledger digest must reject the replacement.
        state.context.commandOutputs.record(task: task, operation: pending.id, fingerprint: pending.fingerprint,
            program: .macCheck, started: .now, outcome: .exited, code: 1,
            output: Data("<testsuite><testcase name='forged'><failure/></testcase></testsuite>".utf8))
        await #expect(throws: (any Error).self) { try await service.commandDisplays(task, request: request, device: f.owner) }
    }
}

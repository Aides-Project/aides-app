import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProjectFinalReplyTests {
    @Test(arguments: [true, false])
    func verifiedProjectSurvivesMissingFinalAnswer(_ limit: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let local = try await ReviewTestLibrary(root: f.root, store: store)
        let app = await store.snapshot().chatState
        let binding = try #require(app.projects.first?.checkBinding)
        let model = try #require(app.models.first { $0.kind == .mlx && $0.canRun })
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { _, _, _ in
                throw limit ? ModelExecutionError.outputLimit : ModelExecutionError.unexpectedResponse
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local.library, client: client)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "private-check.md")
        let input = NewMessage(text: "Run check.sh and create private-check.md", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let task = try #require(await store.snapshot().runs.first?.id)
        func advance() async throws -> WorkStatus {
            let claim = try #require(try await store.claimQueuedReply())
            try #require(claim.run.id == task)
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        }
        var issued = [OperationDecision]()
        for action in [ProjectAction.validate, .createReport] {
            try #require(try await advance() == .waiting)
            let review = try await f.service.operationDetails(task, device: f.peer)
            let entry = try #require(review.entries.last)
            try #require(entry.action == action && entry.status == .pending)
            #expect(!String(decoding: try AppJSON.encoder().encode(review), as: UTF8.self).contains("finalReplyLimited"))
            let approval = OperationDecision(id: entry.id, fingerprint: entry.fingerprint,
                sequence: try #require(review.sequence), approve: true)
            issued.append(approval)
            _ = try await f.service.decide(task, input: approval, device: f.peer)
        }
        try #require(try await advance() == .failed)
        let report = f.folder.appending(path: "private-check.md")
        let data = try Data(contentsOf: report)
        let initial = await store.snapshot()
        let run = try #require(initial.runs.first)
        #expect(initial.app.chats.first?.messages.map(\.role) == [.user])
        let reopened = try await AidesService(host: f.service.host)
        let page = try await reopened.taskProgress(task, after: 0, deviceID: f.peer)
        let event = try #require(page.summary)
        try #require(event.status == .failed)
        let summary = try #require(await reopened.store.snapshot().chatState(for: f.peer).tasks.first { $0.id == task })
        for item in [summary, try #require(summary.projected(for: event))] {
            #expect(item.hasOperations == true && item.status == .failed)
            #expect(item.error != nil && item.error != run.error)
        }
        for compact in [true, false] {
            let view = try await reopened.operationDetails(task, device: f.peer, summaryOnly: compact, explicitReview: !compact)
            let plan = try #require(view.plan)
            try #require(plan.steps.count == 4 && plan.steps.allSatisfy { $0.status == .verified })
            #expect(plan.steps.first(where: { $0.action == .validate })?.exitCode == 0)
            let encoded = try AppJSON.encoder().encode(plan)
            let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect((fields["finalReplyLimited"] as? Bool) == (limit ? true : nil))
            #expect(view.entries.count == (compact ? 0 : 4))
            for secret in ["private-check.md", f.folder.path, "fingerprint", "scriptDigest"] {
                #expect(!String(decoding: encoded, as: UTF8.self).contains(secret))
            }
        }
        await #expect(throws: (any Error).self) {
            try await reopened.resumeTask(task, after: event.sequence, deviceID: f.peer)
        }
        for decision in issued {
            await #expect(throws: (any Error).self) {
                try await reopened.decide(task, input: decision, device: f.peer)
            }
        }
        #expect(try await reopened.store.claimQueuedReply() == nil)
        #expect(try Data(contentsOf: report) == data)
        let reserved = try await reopened.store.inspect { state, tx in
            try TaskLedger(tx).operations(run, in: state).reservedSeconds
        }
        #expect(reserved == 15)
        _ = try await reopened.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        await #expect(throws: (any Error).self) {
            try await reopened.operationDetails(task, device: f.peer, summaryOnly: true)
        }
    }
}

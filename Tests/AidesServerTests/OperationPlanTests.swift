import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OperationPlanTests {
    @Test func sealedPlanFollowsOnlyCommittedStepsAndNeverGrantsApproval() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        let app = await service.store.snapshot().chatState
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "private-report.md")
        let request = NewMessage(text: "Run check.sh and create private-report.md", modelID: fixture.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: fixture.chat.id, input: request, deviceID: fixture.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        func summary(_ host: AidesService) async throws -> OperationPlan {
            let page = try await host.operationDetails(task, device: fixture.peer, summaryOnly: true, explicitReview: false)
            let plan = try #require(page.plan)
            #expect(page.entries.isEmpty && page.sequence == plan.sequence)
            #expect(plan.taskID == task && plan.originMessageID == claim.origin && plan.chatID == fixture.chat.id)
            #expect(plan.workspaceID == claim.owner.workspaceID && plan.attemptID == claim.owner.attemptID)
            let json = String(decoding: try AppJSON.encoder().encode(page), as: UTF8.self)
            for secret in ["private-report.md", fixture.folder.path, "fingerprint", "scriptDigest", "changes"] {
                #expect(!json.contains(secret))
            }
            return plan
        }
        let initial = try await summary(service)
        #expect(initial.steps.map(\.action) == [.inspect, .validate, .createReport, .verifyReport])
        #expect(initial.steps.allSatisfy { $0.status == nil })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        try #require(await runtime.run() == .waiting)
        let waiting = try await summary(service)
        #expect(waiting.status == .waiting && waiting.sequence > initial.sequence)
        #expect(waiting.steps.map(\.id) == initial.steps.map(\.id))
        #expect(waiting.steps.map(\.status) == [.verified, .pending, nil, nil])
        let review = try await service.operationDetails(task, device: fixture.peer)
        #expect(review.plan == waiting)
        let last = try #require(review.entries.last)
        #expect(last.id == waiting.steps[1].id)
        let decline = OperationDecision(id: last.id, fingerprint: last.fingerprint,
                                        sequence: waiting.sequence, approve: false)
        _ = try await service.decide(task, input: decline, device: fixture.peer)
        let reopened = try await AidesService(host: service.host)
        let final = try await summary(reopened)
        #expect(final.status == .cancelled && final.sequence > waiting.sequence)
        #expect(final.steps.map(\.status) == [.verified, .denied, nil, nil])
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appending(path: "private-report.md").path))
        await #expect(throws: (any Error).self) {
            try await reopened.decide(task, input: decline, device: fixture.peer)
        }
        _ = try await reopened.setFolder(fixture.project.id, change: .init(remove: binding.id), device: fixture.owner)
        await #expect(throws: (any Error).self) {
            try await reopened.operationDetails(task, device: fixture.peer, summaryOnly: true)
        }
    }
}

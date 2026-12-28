import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeQueuedCorrectionTests {
    @Test(arguments: ["correction", "newTask", "peer"])
    func onlyAnAuthorizedCorrectionCanSuggestReviewAndItNeverSteers(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let original = "Prepare the announcement for Thursday in the Cedar room."
        let correction = scenario == "newTask" ? "Then plan the catering." :
            "Correction: the announcement should say Friday, not Thursday."
        let parent = try await ContinuityConversation(fixture: f).submit(original)
        let reply = try await f.sendFollowUp(to: parent, mode: .queue, correction,
                                             by: scenario == "peer" ? f.peer : f.owner)
        let child = try #require(reply.queuedTaskID)
        let model = ModelProfile(name: "Local", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        try await store.update { state in
            try state.stopReply(parent, status: .waiting, reason: "needsInput")
            state.app.models.append(model)
            state.revise()
        }
        let snapshot = try await f.service.homeSnapshot(f.owner)
        var settings = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        settings.settings = snapshot.settings
        settings.settings?.modelID = model.id
        _ = try await f.service.homeAction(settings, device: f.owner)
        let now = Date.now
        var state = await store.snapshot()
        let visible = try state.homeSnapshot(for: f.owner, now: now)
        let item = try #require(visible.items.first)
        #expect(item.blockedCount == 1 && !item.suggested && !item.eligible)
        let candidate = HomeObservation.next(in: state, model: model, now: now, excluding: [])
        guard scenario == "correction" else {
            #expect(candidate == nil)
            return
        }
        #expect(state.homeAgent?.settings.modelID == model.id)
        #expect(state.homeSharedFacts(now: now).first?.hasQueuedCorrection == true)
        let work = try #require(candidate)
        #expect(work.hasComparison && work.requiredEvidence == [1, 2] && work.expectedReason == .conflict)
        #expect(work.evidence.count == 2 && work.evidence[0].contains(original) && work.evidence[1].contains(correction))
        #expect(work.item.evidence.isEmpty)
        let positive = HomeAssessment(reason: .conflict, references: ["E1", "E2"], inputTokens: 230,
                                      outputTokens: 8, window: 1024)
        for race in 0..<4 {
            var changed = state
            switch race {
            case 0: changed.context.forgotten[reply.id] = true
            case 1: changed.context.requests[child]?.queuedAfter = UUID()
            case 2: changed.context.requests[parent.run.id]?.followUps?[0].display.status = .withdrawn
            default: changed.disabledMemory = [.chat(parent.chatID)]
            }
            #expect(throws: CancellationError.self) { try work.commit(positive, in: &changed, now: now) }
        }
        var wrong = state
        try work.commit(.init(reason: .ready, references: ["E1", "E2"], inputTokens: 230,
                              outputTokens: 8, window: 1024), in: &wrong, now: now)
        #expect(try wrong.homeSnapshot(for: f.owner, now: now).items.first?.suggested == false)
        try work.commit(positive, in: &state, now: now)
        let updated = try state.homeSnapshot(for: f.peer, now: now)
        #expect(updated.items.first?.suggested == true && updated.items.first?.eligible == false)
        let wire = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
        #expect(!wire.contains(original) && !wire.contains(correction))
        #expect(state.runs.map(\.status) == [.waiting, .queued])
        #expect(state.context.requests[parent.run.id]?.steering.sequence == 0)
        #expect(HomeObservation.next(in: state, model: model, now: now, excluding: []) == nil)
    }
}

import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AboutMeLifetimeTests {
    @Test func pairedChoiceSurvivesOnlyItsOwnSessionAndSubmission() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let credential = try #require(state.tokenOwners.first(where: { $0.value == f.peer })?.key)
        let peer = WorkspaceSession(workspace: workspace, device: f.peer, credential: credential)
        let route = try #require(ChatModelRoute(f.model, in: state.app))
        let edit = AboutMeEdit(workspace: workspace, field: .preferredName, revision: 0, action: .set("Fern"))
        try await store.update { try $0.seedLegacyDetail(edit, device: f.owner) }
        let selection = try await WorkspaceSession.$current.withValue(peer) {
            try await store.update { current in
                let preview = try current.seedLegacyChoice(
                    .init(workspace: workspace, draft: .init(f.chat), model: route), device: f.peer)
                var result = TurnSelection(revision: current.contextRevision ?? 0)
                let use = try #require(preview.use)
                result.preferredName = use
                result.modelID = f.model.id
                result.preferenceRevision = current.app.settings.preferenceRevision
                return result
            }
        }
        let input = NewMessage(text: "Introduce me.", modelID: route.modelID, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        await #expect(throws: (any Error).self) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
        }
        try await WorkspaceSession.$current.withValue(peer) {
            await #expect(throws: (any Error).self) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            await #expect(throws: (any Error).self) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
            }
            try await f.service.seedAcceptedName(in: f.chat.id, input: input, deviceID: f.peer)
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
            #expect(await store.snapshot().runs.count == 1)
        }
        let claim = try #require(try await store.claimQueuedReply())
        let live = await store.snapshot()
        let pin = try #require(live.context.requests[claim.run.id])
        #expect(pin.followUpModes(in: live)?.isEmpty != false)
        let plan = try live.preferredNamePlan(claim, model: f.model)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan,
                                    registry: ComponentRegistry(workspace: f.service.host.directory))
        try policy.validate(live)
        var revoked = live
        revoked.tokenOwners[credential] = nil
        #expect(throws: (any Error).self) { try policy.validate(revoked) }
        var restarted = try AppJSON.decoder().decode(ServerState.self, from: live.workspaceSnapshot())
        try restarted.restoreRows(live.workspaceRows())
        #expect(throws: (any Error).self) { try policy.validate(restarted) }
        var changed = live
        try changed.seedLegacyDetail(.init(workspace: workspace, field: .preferredName, revision: 1, action: .set("Fern")), device: f.owner)
        #expect(throws: (any Error).self) { try policy.validate(changed) }
        var cleared = live
        try cleared.editAboutMe(.init(workspace: workspace, field: .preferredName, revision: 1, action: .clear), device: f.peer)
        #expect(throws: (any Error).self) { try policy.validate(cleared) }
    }

    @Test func validatePlainNamesAndZones() throws {
        for value in ["", "   ", "line\nbreak", "b\u{202e}a", String(repeating: "A", count: 41)] {
            #expect(throws: (any Error).self) { try WorkspaceDetails.checked(value, field: .preferredName) }
        }
        #expect(try WorkspaceDetails.checked(" Mei-Lin ", field: .preferredName) == "Mei-Lin")
        for zone in ["UTC", "Asia/Kolkata", "Australia/Melbourne"] {
            #expect(AboutMeField.zones.contains(zone))
            #expect(try WorkspaceDetails.checked(zone, field: .scheduleTimeZone) == zone)
        }
    }
}

import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct AboutMeRetirementTests {
    @Test func neitherDeviceCanCreateANameOrConvertAStaleSelectionToAnOrdinaryMessage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let state = await store.snapshot()
        let workspace = try #require(state.workspaceID)
        let route = try #require(ChatModelRoute(f.model, in: state.app))
        for device in [f.owner, f.peer] {
            var copy = state
            let edit = AboutMeEdit(workspace: workspace, field: .preferredName, revision: 0, action: .set("Fern"))
            #expect(throws: Abort.self) { try copy.editAboutMe(edit, device: device) }
            #expect(copy.context.details == nil)
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = f.model.id
            choice.preferenceRevision = state.app.settings.preferenceRevision
            choice.preferredName = PreferredNameUse(workspace: workspace, device: device, chat: f.chat.id,
                                                     revision: 1, ticket: UUID())
            let input = NewMessage(text: "Private synthetic draft", modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: choice, expectedRoute: route, requestID: UUID())
            for dedicated in [true, false] {
                await #expect(throws: Abort.self) {
                    try await f.service.message(in: f.chat.id, input: input, deviceID: device, preferredNameRoute: dedicated)
                }
            }
        }
        let after = await store.snapshot()
        #expect(after.runs.count == state.runs.count)
        #expect(after.context.calls.isEmpty && after.context.nameChoices.isEmpty)
        #expect(after.app.chats.first { $0.id == f.chat.id }?.messages.isEmpty == true)
    }
}

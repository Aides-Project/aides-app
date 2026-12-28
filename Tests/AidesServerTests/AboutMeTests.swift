import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AboutMeTests {
    @Test func oneSourceAcrossDevicesIndependentVersionsAndClearFence() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let name = AboutMeEdit(workspace: workspace, field: .preferredName, revision: 0, action: .set("  Orchid-兰  "))
        let time = AboutMeEdit(workspace: workspace, field: .scheduleTimeZone, revision: 0, action: .set("Asia/Tokyo"))
        #expect(throws: (any Error).self) { try state.editAboutMe(name, device: UUID()) }
        try state.editAboutMe(name, device: f.owner)
        try state.editAboutMe(time, device: f.peer)
        let prefs = try state.aboutMe(workspace: workspace, device: f.peer)
        #expect(prefs.preferredName.value == "Orchid-兰")
        #expect(prefs.scheduleTimeZone.value == "Asia/Tokyo")
        #expect(throws: (any Error).self) { try state.editAboutMe(name, device: f.peer) }
        let encoder = AppJSON.encoder()
        for bytes in try [state.workspaceSnapshot(), encoder.encode(state.memorySettings), encoder.encode(state.chatState(for: f.peer))] {
            #expect(!String(decoding: bytes, as: UTF8.self).contains("Orchid"))
        }
        try state.editAboutMe(.init(workspace: workspace, field: .preferredName, revision: 1, action: .clear), device: f.peer)
        let snapshot = try state.workspaceSnapshot()
        var restored = try AppJSON.decoder().decode(ServerState.self, from: snapshot)
        try restored.restoreRows(state.workspaceRows())
        let after = try restored.aboutMe(workspace: workspace, device: f.owner)
        #expect(after.preferredName.revision == 2)
        #expect(after.preferredName.value == nil)
        #expect(after.scheduleTimeZone == prefs.scheduleTimeZone)
        #expect(throws: (any Error).self) { try restored.editAboutMe(name, device: f.owner) }
        #expect(throws: (any Error).self) { try restored.aboutMe(workspace: UUID(), device: f.peer) }
    }
}

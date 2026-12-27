import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DeviceAliasPresentationTests {
    @Test func aliasRequestsPinOnlyTheChosenRevision() throws {
        let workspace = UUID(), a = UUID(), b = UUID()
        let original = DeviceAlias(b, value: "Old")
        var board = DeviceBoard()
        board.aliases = [DeviceAlias(a, value: ""), original]
        var draft = DeviceAliasDraft(original)
        #expect(!draft.dirty && draft.request(workspace: workspace, board: board) == nil)
        draft.value = "  会议室  "
        let call = try #require(draft.request(workspace: workspace, board: board))
        let data = try AppJSON.encoder().encode(call)
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(keys.keys) == ["action", "workspace", "target", "aliasRevision", "name"])
        #expect(call.action == .setAlias && call.target == b && call.name == "会议室")
        #expect(call.aliasRevision == original.revision)
        board.aliases?[0] = DeviceAlias(a, value: "New")
        #expect(draft.request(workspace: workspace, board: board) != nil)
        board.aliases?[1] = DeviceAlias(b, value: "Old")
        #expect(draft.request(workspace: workspace, board: board) == nil)
        #expect(draft.dirty && draft.value == "  会议室  ")
        board.aliases = nil
        #expect(draft.request(workspace: workspace, board: board) == nil)
        board.aliases = [original]
        for invalid in ["name/path", ".hidden", "line\nbreak", "a\u{202E}b", String(repeating: "眼", count: 27)] {
            draft.value = invalid
            #expect(draft.request(workspace: workspace, board: board) == nil)
        }
        draft.value = ""
        #expect(draft.request(workspace: workspace, board: board)?.name == "")
    }

    @Test func userPunctuationSurvivesInTheVisibleName() {
        let workspace = Workspace(preview: true)
        let remote = PairedDevice(name: "Desk · Office")
        workspace.state.devices = [remote]
        #expect(workspace.deviceLabel(remote.id) == remote.name)
        workspace.files.board.aliases = [.init(remote.id, value: "桌面 · 东")]
        #expect(workspace.deviceLabel(remote.id) == "桌面 · 东")
    }

    @Test func sameLabelsBeforeAndAfterRegistrationStayDistinct() {
        let workspace = Workspace(preview: true)
        let a = PairedDevice(name: "Studio"), b = PairedDevice(name: "Studio"), c = PairedDevice(name: "Desk")
        workspace.state.devices = [a, b, c]
        workspace.deviceID = a.id
        workspace.files.board.aliases = [.init(a.id, value: ""), .init(b.id, value: "desk"), .init(c.id, value: "")]
        let remote = workspace.deviceLabel(b.id)
        #expect(remote.hasPrefix("desk [") && remote.contains(b.id.uuidString.prefix(6)))
        #expect(workspace.deviceLabel(c.id).contains(c.id.uuidString.prefix(6)))
        workspace.files.board.profiles = [.init(b.id, alias: "desk", enabled: false)]
        #expect(workspace.deviceLabel(b.id) == remote)
        workspace.files.board.aliases?[1] = DeviceAlias(b.id, value: "楼上")
        #expect(workspace.deviceLabel(b.id) == "楼上")
        #expect(workspace.state.devices[1].name == "Studio")
        #expect(L10n.lookup("Update the workspace server to edit device aliases.", language: .simplifiedChinese)
            == "请更新工作区服务器，以编辑设备别名。")
    }
}

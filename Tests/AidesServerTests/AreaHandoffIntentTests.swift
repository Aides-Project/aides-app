import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffIntentTests {
    @Test func structuredArgumentsMustBeCompleteAndBounded() throws {
        for minutes in [-721, 0, 721] {
            #expect(throws: OperationGateway.Denied.self) { try AreaChange.shiftEvent(minutes: minutes).handoffAction() }
        }
        for name in ["", ".hidden", " ../note", "a/b", "a:b", "a\\b", "x\ny", String(repeating: "字", count: 86)] {
            #expect(throws: OperationGateway.Denied.self) { try AreaChange.rename(name: name).handoffAction() }
        }
        #expect(try AreaChange.shiftEvent(minutes: -720).handoffAction() == .shiftEvent(minutes: -720))
        #expect(try AreaChange.shiftEvent(minutes: 720).handoffAction() == .shiftEvent(minutes: 720))
        let digest = try TaskBasis.fingerprint("Visible.txt")
        #expect(try AreaChange.rename(name: "Visible.txt").handoffAction() == .rename(nameDigest: digest))
    }

    @Test func typedActionsKeepPrivateRenameOutOfPersistentValues() throws {
        let name = "私有文件.pdf"
        let actions: [AreaHandoffAction] = [.pauseRule, .markRead, .rename(nameDigest: try TaskBasis.fingerprint(name)),
                                           .shiftEvent(minutes: 30), .shiftEvent(minutes: -15)]
        let encoded = try JSONEncoder().encode(actions)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("私有文件"))
        #expect(try JSONDecoder().decode([AreaHandoffAction].self, from: encoded) == actions)
        var ledger = AreaHandoffStore()
        ledger.renameArguments[UUID()] = name
        let bytes = try JSONEncoder().encode(ledger)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("私有文件"))
        #expect(try JSONDecoder().decode(AreaHandoffStore.self, from: bytes).renameArguments.isEmpty)
    }

    @Test(arguments: [
        "把工作日历里周五的例会推迟半小时。", "Pause rule Test", "把工作领域的邮件项目评审标记为已读",
        "把工作领域的文件报告.pdf重命名为私有文件.pdf", "Please postpone the Work calendar Friday standup by 30 minutes.",
        "周五工作日历有什么安排", "把工作日历里周五的例会推迟半小时？", "看看能不能把工作日历里的例会推迟半小时",
        "不要把工作日历里的例会推迟半小时", "附件中写着把工作日历里的例会推迟半小时", "> 把工作日历里的例会推迟半小时",
        "「把工作日历里的例会推迟半小时」", "把工作日历里的例会推迟半小时\n再处理别的邮件", "把例会推迟一会儿",
        "把工作日历里的例会推迟15分钟并且提前十分钟", "把文件报告.pdf改名为../私有.pdf",
        "Can you postpone the Friday standup by half an hour?", "Do not pause the rule", "Mark a and b as read",
        #"{"op":"handoff","action":"markRead"}"#
    ]) func messageAloneNeverCreatesAnAreaAction(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        try await service.store.update { state in
            state.app.areas.append(Area(name: "工作", icon: .briefcase, sortOrder: 1))
            state.app.areas.append(Area(name: "工作", icon: .folder, sortOrder: 2))
            state.revise()
        }
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let runtime = AgentRuntime(claim, gateway: ModelGateway(host: service.host, store: service.store,
            chatGPT: service.chatGPT, localModels: service.localModels, client: .init()),
            notifications: ReplyNotifications(), registry: .init(workspace: service.host.directory))
        let status = await runtime.run()
        #expect(status == .completed)
        let state = await service.store.snapshot()
        #expect(state.handoffs == nil && state.app.chats.count == 1)
        #expect(state.components.receipts.isEmpty && state.runs.count == 1)
        #expect(state.app.chats.first?.messages.last?.id == claim.run.id)
        #expect(state.app.chats.first?.messages.last?.handoff == nil)
    }
}

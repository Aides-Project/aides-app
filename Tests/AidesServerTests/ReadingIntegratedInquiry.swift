#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

extension ReadingIntegratedTests {
    /// A new question from the paired reader should observe the earlier
    /// verified results without repeating the report, checks or edits.
    static func verifyInquiry(_ f: OperationFixture, turn: ChatTurnIdentity, model: UUID, device: UUID,
                              chinese: Bool, gateway: ModelGateway, registry: ComponentRegistry,
                              changes: [Change]) async throws -> UUID {
        let service = f.service
        func modificationTimes() throws -> [Date] {
            try changes.map { change in
                let path = f.folder.appending(path: change.path)
                let values = try path.resourceValues(forKeys: [.contentModificationDateKey])
                return try #require(values.contentModificationDate)
            }
        }
        let previous = await service.store.snapshot()
        let dates = try modificationTimes()
        let text = chinese ? "刚才改了哪些文件？" : "Which files did you just change?"
        let request = NewMessage(text: text, modelID: model, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: device)
        let claim = try #require(try await service.store.claimQueuedReply())
        let inquiry = claim.run.id
        let status = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: registry, useLoop: true).run()
        try #require(status == .completed)
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[inquiry])
        #expect(pin.projectWork == nil && pin.editIntent == nil)
        #expect(state.app.metrics.requests == previous.app.metrics.requests)
        #expect(state.context.traces[inquiry]?.calls == 0)
        let summary = try #require(state.runs.first { $0.id == inquiry }?.summary())
        #expect(summary.projectEditHistory == turn.taskID && summary.hasOperations != true)
        for reader in [f.owner, device] {
            let record = try await service.store.editHistory(inquiry, device: reader)
            #expect(record.run == turn.taskID && record.reviews.isEmpty)
            #expect(record.files.map(\.name).sorted() == changes.map(\.path).sorted())
            #expect(record.files.allSatisfy { $0.status == .verified && !$0.canUndo && !$0.canRedo })
        }
        #expect(try modificationTimes() == dates)
        return inquiry
    }
}
#endif

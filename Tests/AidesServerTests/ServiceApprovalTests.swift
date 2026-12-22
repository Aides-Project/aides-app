import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct ServiceApprovalTests {
    @Test func singleUse() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let service = try await AidesService(host:Host(environment:["AIDES_DATA_DIR":root.path]))
        let approvals = ServiceApprovals(), task = UUID(), device = UUID()
        let address = ServiceApprovals.Address(service.store,task:task,device:device)
        let card = ServiceApprovalPrompt(id:UUID(),operationID:UUID(),provider:"Test",account:"Synthetic",
            tool:"read",message:"Preview",question:"Proceed?",choices:[
                .init(id:"allow",label:"Once",persistent:false,denies:false),
                .init(id:"deny",label:"No",persistent:false,denies:true)],expiresAt:.now.addingTimeInterval(30))
        func wait() async throws {
            for _ in 0..<100 {
                if await approvals.prompt(at:address) == card { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            throw ComponentAdapterError.unavailable
        }
        let answer = ServiceApprovalAnswer(id:card.id,operationID:card.operationID,choice:"allow")
        let first = Task { try await approvals.ask(card,at:address,check:{}) }
        defer { first.cancel() }
        try await wait()
        for other in [ServiceApprovals.Address(service.store,task:task,device:UUID()),
                      ServiceApprovals.Address(service.store,task:UUID(),device:device)] {
            #expect(await approvals.prompt(at:other) == nil)
            await #expect(throws:(any Error).self) { try await approvals.answer(answer,at:other) }
        }
        for forged in [ServiceApprovalAnswer(id:card.id,operationID:UUID(),choice:"allow"),
                       .init(id:UUID(),operationID:card.operationID,choice:"allow"),
                       .init(id:card.id,operationID:card.operationID,choice:"other")] {
            await #expect(throws:(any Error).self) { try await approvals.answer(forged,at:address) }
        }
        try await approvals.answer(answer,at:address)
        #expect(try await first.value == "allow")
        await #expect(throws:(any Error).self) { try await approvals.answer(answer,at:address) }
        let revoked = Mutex(false)
        let second = Task {
            try await approvals.ask(card,at:address) {
                if revoked.withLock({$0}) { throw ComponentAdapterError.denied }
            }
        }
        defer { second.cancel() }
        try await wait()
        revoked.withLock { $0 = true }
        #expect(await approvals.prompt(at:address) == nil)
        #expect(try await second.value == nil)
        let third = Task { try await approvals.ask(card,at:address,check:{}) }
        try await wait()
        third.cancel()
        _ = try? await third.value
        #expect(await approvals.prompt(at:address) == nil)
    }
}

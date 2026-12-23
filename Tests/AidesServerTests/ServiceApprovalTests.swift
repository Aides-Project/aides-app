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
        let origin = PairedDevice(name:"Origin"), peer = PairedDevice(name:"Peer")
        try await service.store.update { $0.app.devices += [origin,peer] }
        let approvals = ServiceApprovals(), task = UUID(), device = origin.id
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
        let alternate = ServiceApprovals.Address(service.store,task:task,device:peer.id)
        #expect(await approvals.prompt(at:alternate) == card)
        try await approvals.answer(answer,at:alternate)
        let accepted = try #require(try await first.value)
        #expect(accepted.choice == "allow" && accepted.device == peer.id)
        await #expect(throws:(any Error).self) { try await approvals.answer(answer,at:address) }
        let race = Task { try await approvals.ask(card,at:address,check:{}) }
        defer { race.cancel() }
        try await wait()
        let refuse = ServiceApprovalAnswer(id:card.id,operationID:card.operationID,choice:"deny")
        let winners = await withTaskGroup(of:UUID?.self) { group in
            for (sender, vote) in [(address,answer),(alternate,refuse)] {
                group.addTask {
                    do { try await approvals.answer(vote,at:sender); return sender.device }
                    catch { return nil }
                }
            }
            var ids = [UUID]()
            for await result in group { if let result { ids.append(result) } }
            return ids
        }
        let outcome = try #require(try await race.value)
        #expect(winners == [outcome.device])
        #expect(outcome.choice == (outcome.device == device ? "allow" : "deny"))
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
        let revokedPeer = Task { try await approvals.ask(card,at:address,check:{}) }
        try await wait()
        try await service.store.update { $0.app.devices.removeAll { $0.id == peer.id } }
        await #expect(throws:(any Error).self) { try await approvals.answer(answer,at:alternate) }
        #expect(await approvals.prompt(at:address) == card)
        await approvals.invalidate(service.store,device:device)
        #expect(try await revokedPeer.value == nil)
        let expiring = ServiceApprovalPrompt(id:UUID(),operationID:UUID(),provider:"Test",account:"Synthetic",
            tool:"read",message:"Preview",question:"Proceed?",choices:card.choices,expiresAt:.now.addingTimeInterval(0.2))
        #expect(try await approvals.ask(expiring,at:address,check:{}) == nil)
        #expect(await approvals.prompt(at:address) == nil)
        let third = Task { try await approvals.ask(card,at:address,check:{}) }
        try await wait()
        third.cancel()
        _ = try? await third.value
        #expect(await approvals.prompt(at:address) == nil)
    }
}

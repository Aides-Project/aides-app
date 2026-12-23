import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct DatasetSharingTests {
    @Test func shareOnlySelectedScalarsUntilRevokedOrExpired() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let host = try AidesServer.Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
        let source = Area(name:"Source",icon:.folder,sortOrder:0)
        let target = Area(name:"Target",icon:.book,sortOrder:1)
        let other = Area(name:"Sibling",icon:.book,sortOrder:2)
        let owner = PairedDevice(name:"Owner"), peer = PairedDevice(name:"Peer")
        let definition = try JSONDecoder().decode(CJ.self,from:Data(#"""
        {"id":"ledger","version":1,"collections":[{"id":"rows","references":{"link":"rows"},"schema":{"type":"object","properties":{
        "link":{"type":"string"},
        "id":{"type":"string"},"amount":{"type":"string","format":"decimal"},"note":{"type":"string"},
        "nested":{"type":"object"},"key":{"type":"string","format":"credential"}}}}]}
        """#.utf8))
        let dataset = try await service.store.update { state in
            state.app.devices += [owner,peer]
            state.app.areas += [source,target,other]
            var set = ComponentDataset(area:source.id,name:"Sensitive ledger",definition:definition)
            set.records["rows"] = (0..<55).map { n in
                CJ.object(["id":.string("private-\(n)"),"amount":.string("\(n).00"),"note":.string("hidden"),
                           "nested":.object(["secret":.string("hidden")]),"key":.string("credential-ref")])
            }
            state.components.datasets[set.id] = set
            return set.id
        }
        func submit(_ action:String, _ area:UUID, _ extra:[String:CJ], _ device: UUID) async throws -> CJ {
            var payload = extra
            if payload["workspaceID"] == nil {
                payload["workspaceID"] = .id(try #require(await service.store.snapshot().workspaceID))
            }
            payload["area"] = .id(area)
            payload["action"] = .string(action)
            if action != "shares" { payload["revision"] = .int(await service.store.snapshot().contextRevision ?? 0) }
            return try await gateway.manage(.object(payload),device:device,service:service)
        }
        func grant(_ fields:[String], duration:Int = 3600) async throws -> UUID {
            let row = try await submit("share",source.id,["target":.id(target.id),"dataset":.id(dataset),
                "collection":.string("rows"),"duration":.int(duration),"fields":.array(fields.map(CJ.string))],owner.id)
            return try row.identifier("id")
        }
        for disallowed in [[],["id"],["link"],["key"],["nested"],["unknown"],["amount","amount"]] {
            await #expect(throws:(any Error).self) { try await grant(disallowed) }
        }
        await #expect(throws:(any Error).self) { try await grant(["amount"],duration:0) }
        await #expect(throws:(any Error).self) { try await grant(["amount"],duration:604801) }
        let mismatched = ["workspaceID":CJ.id(UUID())]
        await #expect(throws:(any Error).self) { try await submit("shares",source.id,mismatched,peer.id) }
        await #expect(throws:(any Error).self) {
            try await submit("share", source.id, ["workspaceID":.id(UUID()), "target":.id(target.id),
                "dataset":.id(dataset), "collection":.string("rows"), "duration":.int(60),
                "fields":.array([.string("amount")])], peer.id)
        }
        let id = try await grant(["amount"])
        let selector: [String:CJ] = ["share":.id(id)]
        let sourceIndex = try await submit("shares",source.id,[:],owner.id)
        #expect(sourceIndex["outgoing"]?.list.first?["id"] == .id(id))
        let targetIndex = try await submit("shares",target.id,[:],peer.id)
        #expect(targetIndex["incoming"]?.list.first?["fields"] == .array([.string("amount")]))
        #expect(targetIndex["incoming"]?.list.first?["dataset"] == nil)
        let first = try await submit("shares",target.id,selector,peer.id)
        #expect(first["items"]?.list.count == 50 && first["next"]?.intValue == 50)
        #expect(first["items"]?.list.first == .object(["amount":.string("0.00")]))
        let second = try await submit("shares",target.id,["share":.id(id),"offset":.int(50)],peer.id)
        #expect(second["items"]?.list.count == 5 && second["next"] == .null)
        let projection = String(decoding:try JSONEncoder().encode([first,second,targetIndex]),as:UTF8.self)
        for term in ["private-", "hidden", "credential-ref", "Sensitive ledger",dataset.uuidString] {
            #expect(!projection.contains(term))
        }
        let state = await service.store.snapshot()
        #expect(state.bindings?.isEmpty != false && state.components.settings.isEmpty)
        #expect(try state.componentCatalog(.object(["area":.id(target.id)]))["datasets"] == .array([]))
        await #expect(throws:(any Error).self) { try await submit("shares",other.id,selector,peer.id) }
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,selector,UUID()) }
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,["share":.id(id),"fields":.array([.string("note")])],peer.id) }
        await #expect(throws:(any Error).self) { try await submit("unshare",target.id,selector,peer.id) }
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,["project":.id(UUID()),"share":.id(id)],peer.id) }
        let reopened = try await AidesService(host:host)
        let check = try await gateway.manage(.object(["action":.string("shares"),"area":.id(target.id),"share":.id(id)]),
                                             device:peer.id,service:reopened)
        #expect(check == first)
        await #expect(throws:(any Error).self) {
            try await submit("unshare", source.id, ["workspaceID":.id(UUID()), "share":.id(id)], peer.id)
        }
        _ = try await submit("unshare",source.id,selector,peer.id)
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,selector,peer.id) }
        let temporary = try await grant(["amount"],duration:1)
        try await Task.sleep(for:.milliseconds(1100))
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,["share":.id(temporary)],peer.id) }
        let changed = try await grant(["amount"])
        try await service.store.update { state in state.components.datasets[dataset]?.definition = .object([:]) }
        await #expect(throws:(any Error).self) { try await submit("shares",target.id,["share":.id(changed)],peer.id) }
        try await service.store.update { state in
            state.components.datasets[dataset]?.definition = definition
            state.app.devices.removeAll { $0.id == owner.id }
        }
        do {
            _ = try await submit("shares",target.id,["share":.id(changed)],peer.id)
            Issue.record("Access with a revoked grantor")
        } catch let error as Abort { #expect(error.status == .forbidden) }
        try await service.store.update { state in state.app.devices.append(owner) }
        let prior = await service.store.snapshot().contextRevision ?? 0
        _ = try await service.revoke(owner.id, deviceID: peer.id)
        let updated = await service.store.snapshot()
        #expect(updated.contextRevision == prior + 1)
        #expect(updated.components.shares?[changed] == nil)
        #expect(updated.components.datasets[dataset] != nil)
        let refreshed = try await submit("shares", target.id, [:], peer.id)
        #expect(refreshed["incoming"] == .array([]))
    }
}

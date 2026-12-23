#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension OneDriveTests {
    func exerciseCopy(peer: Peer, service: AidesService, owner: UUID, remote: UUID, source: ComponentBinding,
                      second: UUID, operations: [String], listing: CJ, files: String, transfer: String,
                      delivery: ComponentDelivery) async throws {
        let registry = ComponentRegistry(workspace:service.host.directory)
        let workspace = try #require(await service.store.snapshot().workspaceID)
        // The same visible resource name and service IDs belong to two
        // independently authenticated connections in the same Area.
        let target = try await service.store.update { state in
            try state.saveBinding(.object(["installation":.string(source.component), "area":.id(source.area),
                "kind":.string("connector"), "entry":.string("onedrive"), "connection":.id(second),
                "resources":.array([.string("D/F")]), "operations":.array(operations.map(CJ.string))]), registry:registry)
            let target = try #require(state.bindings?.last)
            for page in Set([files,transfer]) {
                try state.saveBinding(.object(["installation":.string(source.component),"area":.id(source.area),
                    "kind":.string("view"),"entry":.string(page),"connector":.id(target.id)]), registry:registry)
            }
            return target
        }
        let state = await service.store.snapshot()
        let locations = try state.fileLocations(workspace:workspace,area:source.area,project:nil,device:remote,desktops:[])
        let from = try #require(locations.first { $0.binding.id == source.id && $0.provider == .onedrive })
        let to = try #require(locations.first { $0.binding.id == target.id && $0.provider == .onedrive })
        let account = try #require(state.accounts.links[second]?.account)
        #expect(from.location.account != to.location.account && from.location.root != to.location.root)
        #expect(from.location.actions.contains(.read) && to.location.actions.contains(.create))
        // Go through the same location gateway as the native Files browser.
        // Only the network transport goes to the synthetic HTTPS peer.
        func browse(_ destination: ResolvedFileLocation, item: String? = nil, offset: Int = 0,
                    query: String = "") async throws -> FileLocationReply {
            let request = FileLocationRequest(workspace:workspace, area:source.area,
                reference:destination.location.reference,action:.browse,item:item,offset:offset,query:query)
            return try await service.fileLocation(request,device:remote,delivery:delivery)
        }
        let first = try await browse(from)
        #expect(first.status == .available && first.items.count == listing["items"]?.list.count)
        let file = try #require(first.items.first { $0.name == "note.txt" })
        let folder = try #require(try await browse(to).items.first { $0.kind == "folder" && $0.name == "Sub" })
        let child = try await browse(to,item:folder.id,query:"NOTE")
        #expect(child.items.map(\.name) == ["note.txt"])
        #expect(child.items.first?.version != file.version)
        await #expect(throws:ComponentAdapterError.denied) { try await browse(from,item:folder.id) }
        await #expect(throws:ComponentAdapterError.denied) {
            try await service.resolveFileLocation(from.location.reference,item:file.id,device:owner)
        }
        try peer.scenario("paged")
        let paged = try await browse(from)
        #expect(paged.items.count == 100)
        if from.operations[.browse]?.definition["input"]?["properties"]?["offset"] != nil {
            #expect(paged.status == .available && paged.next == 100)
            let last = try await browse(from,offset:100)
            #expect(last.items.map(\.name) == ["résumé.txt"] && last.next == nil)
        } else {
            #expect(paged.status == .partial && paged.next == nil)
            await #expect(throws:ComponentAdapterError.invalid) { try await browse(from,offset:100) }
        }
        let match = try await browse(from,query:"RESUME")
        #expect(match.items.map(\.name) == ["résumé.txt"] && match.next == nil)
        for (scenario, status) in [("limited", FileLocationStatus.unavailable), ("restricted", .denied)] {
            try peer.scenario(scenario)
            let failure = try await browse(from)
            #expect(failure.status == status && failure.items.isEmpty && failure.next == nil)
        }
        try peer.scenario("copy")
        func plan(_ name: String) -> FileCopyPlan {
            .init(source:from.location.reference,item:file.id,target:to.location.reference,folder:folder.id,name:name)
        }
        await #expect(throws:ComponentAdapterError.conflict) {
            try await service.fileCopy(.prepare(plan("NOTE.TXT")),device:remote)
        }
        let frames = peer.root.appending(path:"copies")
        #expect(!FileManager.default.fileExists(atPath:frames.path))
        func save(_ name: String, scenario: String) async throws -> FileCopyStatus {
            try peer.scenario("copy")
            let proposal = try await service.fileCopy(.prepare(plan(name)),device:remote)
            let id = try #require(proposal.id)
            let review = try await service.fileCopy(.status(workspace:workspace,id:id),device:owner)
            #expect(review.status == .waiting && review.review?.bytes == 4)
            let decision = FileCopyRequest.approve(workspace:workspace,id:id,approval:try #require(review.review?.approval))
            try peer.scenario(scenario)
            _ = try await service.fileCopy(decision,device:owner)
            for _ in 0..<400 {
                let result = try await service.fileCopy(.status(workspace:workspace,id:id),device:remote)
                if !result.status.running {
                    await #expect(throws:(any Error).self) { try await service.fileCopy(decision,device:owner) }
                    return result.status
                }
                try await Task.sleep(for:.milliseconds(25))
            }
            throw AppleFailure.timeout
        }
        #expect(try await save("stale.txt",scenario:"copySourceChanged") == .conflict)
        #expect(try await save("changed.txt",scenario:"copyFolderChanged") == .conflict)
        #expect(!FileManager.default.fileExists(atPath:frames.path))
        #expect(try await save("collision.txt",scenario:"copyConflict") == .conflict)
        #expect(try await save("saved.txt",scenario:"copy") == .verified)
        #expect(try await save("mismatch.txt",scenario:"copyMismatch") == .unknown)
        #expect(try await save("lost.txt",scenario:"copyDropped") == .unknown)
        #expect(try String(contentsOf:frames,encoding:.utf8) == String(repeating:"PUT\n",count:4))
        try peer.scenario("copy")
        let pending = try await service.fileCopy(.prepare(plan("pause.txt")),device:remote)
        let decision = FileCopyRequest.approve(workspace:workspace,id:try #require(pending.id),
                                               approval:try #require(pending.review?.approval))
        let gateway = OperationGateway(registry:registry)
        for paused in [true,false] {
            let action: CJ = .object(["action":.string("pauseAccount"), "workspaceID":.id(workspace),
                "account":.id(account),"connection":.id(second),"paused":.bool(paused),
                "revision":.int(await service.store.snapshot().contextRevision ?? 0)])
            _ = try await gateway.pauseAccount(action,device:owner,service:service)
            let current = try await service.store.snapshot().fileLocations(workspace:workspace,area:source.area,
                project:nil,device:remote,desktops:[])
            let updated = try #require(current.first { $0.provider == .onedrive && $0.binding.id == target.id })
            #expect(updated.location.status == (paused ? .paused : .available))
            #expect(updated.location.actions.isEmpty == paused)
            #expect(updated.location.reference != to.location.reference)
            #expect(current.contains { $0.location.reference == from.location.reference })
            await #expect(throws:(any Error).self) { try await service.fileCopy(decision,device:remote) }
            await #expect(throws:ComponentAdapterError.denied) { try await browse(to,item:folder.id) }
            if !paused {
                await #expect(throws:ComponentAdapterError.denied) { try await browse(updated,item:folder.id) }
                let fresh = try #require(try await browse(updated).items.first { $0.name == "Sub" })
                let saved = try await browse(updated,item:fresh.id,query:"saved.txt")
                #expect(saved.items.map(\.name) == ["saved.txt"])
            }
        }
        let revoked = try await gateway.manage(.object(["action":.string("disconnect"), "connection":.id(second),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner,service:service)
        #expect(revoked["local"] == .string("disconnected"))
        let reopened = try await AidesService(host:service.host)
        let current = try await reopened.fileLocation(.init(workspace:workspace,area:source.area),device:remote,delivery:delivery)
        #expect(current.locations.map(\.reference) == [from.location.reference])
        let restored = await reopened.store.snapshot()
        #expect(restored.components.fileCopies?.values.filter { $0.status == .verified }.count == 1)
        #expect(restored.components.fileCopies?.values.filter { $0.status == .unknown }.count == 2)
        await #expect(throws:ComponentAdapterError.denied) {
            try await reopened.resolveFileLocation(from.location.reference,item:file.id,device:remote)
        }
        #expect(try String(contentsOf:frames,encoding:.utf8) == String(repeating:"PUT\n",count:4))
    }
}
#endif

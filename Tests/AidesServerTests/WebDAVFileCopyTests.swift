#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension WebDAVTests {
    /// Exercise the native file-copy API with a separately installed Files
    /// connector. Neither side receives the other connector's file tokens.
    func roundTrip(_ archive: LocalImport, entry: String, endpoint: String,
                   root: URL, transport: ServiceTransport) async throws {
        let f = try await FileSaveFixture.make(root.appending(path:"copy"),grants:["list","read","transfer"])
        let area = f.page.area, service = f.service
        let registry = ComponentRegistry(workspace:service.host.directory)
        let installation = try await service.store.update { state in
            state.devices?.profiles[0].verifiedHost = true
            try registry.install(archive,state:&state)
            let installed = try #require(state.installed?.values.first { $0.storageKey != f.page.component }?.installation)
            state.components.areaMembers = [area:[f.page.component,installed.uuidString]]
            return installed
        }
        let state = await service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let registration = CJ.object([
            "action":.string("connect"),"installation":.id(installation),"entry":.string(entry),
            "origin":.string(WebDAVService.origin),"declaration":.string("webdav"),"name":.string("DAV"),
            "method":.string("appPassword"),"subject":.string("test"),"secret":.string("fixture"),
            "endpoint":.string(endpoint),"hostCapabilities":HostCapability.advertisement,
            "revision":.int(state.contextRevision ?? 0),"scopes":.array(["dav.list","dav.read","dav.create"].map(CJ.string))
        ])
        let grant = try await OperationGateway(registry:registry).manage(registration,device:f.second,service:service)
        let account = try grant.identifier("connection")
        try await service.store.update { state in
            let operations = ["browse","download","upload"]
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array([.string("dav")]),"connection":.id(account),
                "operations":.array(operations.map(CJ.string))]),registry:registry)
            let binding = try #require(state.bindings?.last)
            let views = try #require(state.installed?[installation.uuidString]?.manifest.views)
            for view in views {
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area),"kind":.string("view"),
                    "entry":.string(view.id),"connector":.id(binding.id)]),registry:registry)
            }
        }
        let all = try await service.fileLocation(.init(workspace:workspace,area:area),device:f.second)
        let local = try #require(all.locations.first { $0.provider == .host }?.reference)
        let remote = try #require(all.locations.first { $0.provider == .webdav }?.reference)
        let localListing = try await service.fileLocation(.init(workspace:workspace,area:area,reference:local,action:.browse),device:f.second)
        let source = try #require(localListing.items.first { $0.name == "a.txt" })
        func outbound(_ name:String) -> FileCopyRequest {
            .prepare(.init(source:local,item:source.id,target:remote,name:name))
        }
        func approve(_ reply: FileCopyReply) async throws -> FileCopyStatus {
            let id = try #require(reply.id)
            let current = try await service.fileCopy(.status(workspace:workspace,id:id),device:f.first)
            let proof = try #require(current.review?.approval)
            let vote = FileCopyRequest.approve(workspace:workspace,id:id,approval:proof)
            _ = try await service.fileCopy(vote,device:f.first)
            let result = try await f.copyStatus(id)
            await #expect(throws:(any Error).self) { try await service.fileCopy(vote,device:f.first) }
            return result.status
        }
        let calls = root.appending(path:"calls")
        let partial = root.appending(path:"partial")
        try Data().write(to:partial)
        await #expect(throws:ComponentAdapterError.unavailable) {
            try await service.fileCopy(outbound("partial.txt"),device:f.second)
        }
        try FileManager.default.removeItem(at:partial)
        let upload = try await service.fileCopy(outbound("fresh.txt"),device:f.second)
        #expect(upload.status == .waiting && upload.review?.bytes == 3)
        #expect(try !String(contentsOf:calls,encoding:.utf8).contains("PUT fresh.txt"))
        #expect(try await approve(upload) == .verified)
        #expect(try Data(contentsOf:f.folder.appending(path:"a.txt")) == Data("abd".utf8))
        for duplicate in ["fresh.txt","FRESH.txt"] {
            await #expect(throws:ComponentAdapterError.conflict) {
                try await service.fileCopy(outbound(duplicate),device:f.second)
            }
        }

        // Use a real PROPFIND and F01 projection to obtain a scoped ticket.
        let resolved = try await service.resolveFileLocation(remote,item:nil,device:f.second)
        let browse = FileLocationRequest(workspace:workspace,area:area,reference:remote,action:.browse)
        let payload = CJ.object(["action":.string("invoke"),"hostCapabilities":HostCapability.advertisement,
            "binding":.id(resolved.page.id),"area":.id(area),"version":.int(resolved.page.version),
            "operation":.string("browse"),"readOnly":.bool(true),"requestID":.id(UUID()),
            "presentationVersion":.int(4),"input":try resolved.browseInput(browse)])
        let listing = try await service.invokePage(payload,device:f.second,delivery:.init(testHostHandler:{
            try await ServiceHost.execute($0,transport:transport)
        }))
        let tickets = try await FileLocationProjection.page(#require(listing["data"]),resolved:resolved,
            request:browse,device:f.second,store:service.store)
        let file = try #require(tickets.items.first { $0.name == "fresh.txt" })
        let unversioned = try #require(tickets.items.first { $0.name == "no-tag" })
        #expect(!unversioned.actions.contains(.read) && file.actions.contains(.read))
        func inbound(_ name:String) -> FileCopyRequest {
            .prepare(.init(source:remote,item:file.id,target:local,name:name))
        }
        let download = try await service.fileCopy(inbound("returned.txt"),device:f.second)
        #expect(try await approve(download) == .verified)
        #expect(try Data(contentsOf:f.output.appending(path:"returned.txt")) == Data("abd".utf8))

        let staleFolder = try await service.fileCopy(outbound("changed.txt"),device:f.second)
        let stale = try await service.fileCopy(inbound("stale.txt"),device:f.second)
        let changed = root.appending(path:"changed")
        try Data().write(to:changed)
        #expect(try await approve(staleFolder) == .conflict)
        #expect(try await approve(stale) == .conflict)
        try FileManager.default.removeItem(at:changed)
        #expect(!FileManager.default.fileExists(atPath:f.output.appending(path:"stale.txt").path))

        for (name, status) in [("race.txt",FileCopyStatus.conflict),("different.txt",.unknown),("lost.txt",.unknown)] {
            let proposal = try await service.fileCopy(outbound(name),device:f.second)
            #expect(try await approve(proposal) == status)
            let log = try String(contentsOf:calls,encoding:.utf8)
            #expect(log.components(separatedBy:"PUT " + name + "\n").count == 2)
        }
        let cancelled = try await service.fileCopy(outbound("cancelled.txt"),device:f.second)
        let id = try #require(cancelled.id)
        let cancel = try await service.fileCopy(.cancel(workspace:workspace,id:id),device:f.second)
        #expect(cancel.status == .cancelled)
        let revoked = try await service.fileCopy(outbound("revoked.txt"),device:f.second)
        let request = FileCopyRequest.approve(workspace:workspace,id:try #require(revoked.id),
            approval:try #require(revoked.review?.approval))
        let disconnect = CJ.object(["action":.string("disconnect"),"connection":.id(account),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement])
        _ = try await OperationGateway(registry:registry).manage(disconnect,device:f.first,service:service)
        await #expect(throws:(any Error).self) { try await service.fileCopy(request,device:f.second) }
        let log = try String(contentsOf:calls,encoding:.utf8)
        for path in ["partial","changed","FRESH","revoked","cancelled"] {
            #expect(!log.contains("PUT " + path + ".txt"))
        }
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"leak").path))
    }
}
#endif

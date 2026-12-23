#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension ComponentFileCopyLoopbackTests {
    /// Real server, independent paired clients and a real file adapter. Substitute
    /// only the user picker, interactive console and volatile bookmark store.
    func exerciseDeviceCopy(original: URL, copies: URL, admin: ComponentClient,
                            local: ServerClient, remote: ServerClient, workspace: UUID,
                            area: UUID, host: UUID, device: UUID, installation: JSON,
                            generation: JSON) async throws {
        let synthetic = FileDeviceSample()
        try synthetic.setup()
        defer { synthetic.cleanup() }
        let root = synthetic.root.appending(path: original.deletingLastPathComponent().lastPathComponent)
        try LocalImport.makeDirectory(root)
        let other = root.appending(path: original.lastPathComponent)
        let sample = Data(repeating: 0xff, count: FileCopyPlan.maximumBytes)
        let different = Data(repeating: 0x00, count: sample.count)
        try sample.write(to: original, options: .atomic)
        try different.write(to: other, options: .withoutOverwriting)
        let vault = synthetic.vault()
        let roots = AppleFileRoots(vault: vault) { request in
            #expect(request.invocation.target == device && request.invocation.origin == host)
            #expect(Set(request.actions) == ["browse","details","read","create"])
            return .init(url: root, syncFolder: false)
        }
        roots.start(workspace: workspace, device: device, protected: { [] })
        let adapter = AppleFilesAdapter(roots: roots, presentation: nil)
        let registry = AppleServiceRegistry([adapter], session: { .interactive })
        let bridge = AppleDesktopBridge(workspace: workspace, device: device, registry: registry, connected: { true }) {
            try await remote.post(["apple-bridge"], body: $0)
        }
        defer { bridge.stop(); roots.stop() }
        _ = try await bridge.poll()
        bridge.start()
        let scope: JSON = .object([
            "area": .string(area.uuidString), "installation": installation, "kind": .string("connector"),
            "entry": .string("device"), "enabled": .bool(true), "projects": .array([]),
            "operations": .array(["browse","details","read","create"].map(JSON.string)),
            "eligible": .bool(false), "appleCloud": .bool(false)
        ])
        let selection = try await admin.request("appleSelect", [
            "workspaceID": .string(workspace.uuidString), "target": .string(device.uuidString),
            "revision": .number(Double(try #require(admin.revision))), "generation": generation, "scope": scope,
            "hostCapabilities": HostCapability.advertisement
        ])
        let ticket = try #require(selection["ticket"])
        var result = selection
        for _ in 0..<100 where result["label"] == nil {
            try await Task.sleep(for: .milliseconds(50))
            result = try await admin.request("applePoll", ["ticket":ticket,"workspaceID":.string(workspace.uuidString)])
            try #require(result["failure"] == nil)
        }
        try #require(result.text("label").hasPrefix(root.lastPathComponent))
        #expect(result["resourceID"] == nil)
        let choice = scope.updating("appleTicket", ticket)
        try await admin.change("bind", ["binding":choice], at: try #require(admin.revision))
        let connector = try #require(admin.bindings.first { $0.text("entry") == "device" })
        let page = JSON.object(["area":.string(area.uuidString),"installation":installation,
            "entry":.string("locations"),"kind":.string("view"),"connector":.string(connector.fieldID)])
        try await admin.change("bind", ["binding":page], at: try #require(admin.revision))

        func locations(_ location: FileLocation? = nil) async throws -> FileLocationReply {
            if let location {
                let request = FileLocationRequest(workspace:workspace, area:area, reference:location.id, action:.browse)
                return try await remote.post(["file-locations"], body: request, waitingForApple: request.waitsForApple(at: location))
            }
            return try await remote.post(["file-locations"], body: FileLocationRequest(workspace:workspace,area:area))
        }
        let all = try await locations()
        func submit(_ request: FileCopyRequest, from client: ServerClient) async throws -> FileCopyReply {
            let destination: FileLocation?
            if case .prepare(let plan) = request {
                destination = all.locations.first { $0.id == plan.target }
            } else { destination = nil }
            return try await client.post(["file-copy"], body: request, waitingForApple: request.waitsForApple(at: destination))
        }
        let server = try #require(all.locations.first { $0.provider == .host && $0.device == host })
        let client = try #require(all.locations.first { $0.provider == .apple && $0.device == device })
        for endpoint in [server,client] {
            try #require(endpoint.status == .available && endpoint.actions.contains(.read) && endpoint.actions.contains(.create))
        }
        let source = try #require(try await locations(server).items.first)
        let listing = try await locations(client)
        try #require(listing.status == .available)
        let peer = try #require(listing.items.first)
        #expect(source.name == peer.name && source.size == peer.size && source.id != peer.id)
        let swapped = FileCopyPlan(source: server.reference, item: peer.id, target: client.reference,name:"mixed.bin")
        #expect(try await submit(.prepare(swapped), from:remote).status == .denied)
        let forward = FileCopyPlan(source:server.reference,item:source.id,target:client.reference,name:"from-host.bin")
        let reverse = FileCopyPlan(source:client.reference,item:peer.id,target:server.reference,name:"from-peer.bin")
        func review(_ plan: FileCopyPlan) async throws -> (UUID, FileCopyRequest) {
            let proposed = try await submit(.prepare(plan), from:remote)
            try #require(proposed.status == .waiting)
            let id = try #require(proposed.id)
            let inspected = try await submit(.status(workspace:workspace,id:id), from:local)
            let details = try #require(inspected.review)
            #expect(details.source.reference == plan.source && details.target.reference == plan.target)
            #expect(details.host == host && details.origin == device)
            #expect(details.original == original.lastPathComponent && details.bytes == sample.count && details.name == plan.name)
            #expect(details.approval != proposed.review?.approval)
            return (id,.approve(workspace:workspace,id:id,approval:details.approval))
        }
        func approve(_ id: UUID, _ vote: FileCopyRequest) async throws -> FileCopyStatus {
            let inspect = FileCopyRequest.status(workspace:workspace,id:id)
            var receipt = try await submit(vote, from:local)
            try #require(receipt.status == .reading)
            for _ in 0..<200 where receipt.status.running {
                try await Task.sleep(for:.milliseconds(50))
                receipt = try await submit(inspect, from:remote)
            }
            #expect(try await submit(inspect, from:local) == receipt)
            #expect(try await submit(vote, from:local).status == .denied)
            #expect(receipt.review == nil)
            return receipt.status
        }
        let (cancelled, cancelVote) = try await review(forward)
        #expect(try await submit(.cancel(workspace:workspace,id:cancelled), from:remote).status == .cancelled)
        #expect(try await submit(cancelVote, from:local).status == .denied)
        #expect(try FileManager.default.contentsOfDirectory(atPath:root.path) == [original.lastPathComponent])
        for plan in [forward,reverse] {
            let (id,vote) = try await review(plan)
            let outcome = try await approve(id,vote)
            try #require(outcome == .verified)
            let onDevice = plan.target == client.reference
            let file = (onDevice ? root : copies).appending(path:plan.name)
            #expect(try Data(contentsOf:file) == (onDevice ? sample : different))
        }
        let race = FileCopyPlan(source:server.reference,item:source.id,target:client.reference,name:"race.bin")
        let (pending, vote) = try await review(race)
        let winner = Data("concurrent".utf8)
        let target = root.appending(path:race.name)
        try winner.write(to:target,options:.withoutOverwriting)
        let outcome = try await approve(pending,vote)
        #expect(outcome == .conflict)
        #expect(try Data(contentsOf:target) == winner)
        // A host-only approval can survive removal of the peer's page and pairing.
        let localListing: FileLocationReply = try await local.post(["file-locations"],body:FileLocationRequest(
            workspace:workspace,area:area,reference:server.reference,action:.browse))
        let localItem = try #require(localListing.items.first)
        let independent = FileCopyPlan(source:server.reference,item:localItem.id,target:server.reference,name:"local.bin")
        let own = try await submit(.prepare(independent),from:local)
        let ownID = try #require(own.id)
        let last = FileCopyPlan(source:client.reference,item:peer.id,target:server.reference,name:"revoked.bin")
        let (revoked, late) = try await review(last)
        try await admin.change("remove",["binding":.string(client.reference.page.uuidString)],at:try #require(admin.revision))
        #expect(try await submit(late, from:local).status == .denied)
        let receipt = try await submit(.status(workspace:workspace,id:revoked),from:remote)
        #expect(receipt.review == nil && receipt.status == .expired)
        #expect(try await locations().locations.map(\.device) == [host])
        let fromPeer = FileCopyPlan(source:server.reference,item:source.id,target:server.reference,name:"late.bin")
        let (withdrawn, lateVote) = try await review(fromPeer)
        let unpaired: AppState = try await local.delete(["devices",device.uuidString])
        #expect(!unpaired.devices.contains { $0.id == device })
        #expect(try await submit(lateVote,from:local).status == .denied)
        let pendingCopies = try await submit(.pending(workspace:workspace,area:area,project:nil),from:local)
        #expect(pendingCopies.pending == [ownID])
        // ConnectionRequests translates an unauthenticated response into session
        // cancellation. Replay the old credential directly to verify the HTTP boundary.
        let stale = ServerClient(endpoint:remote.endpoint,credential:remote.credential)
        do {
            _ = try await submit(.status(workspace:workspace,id:withdrawn),from:stale)
            Issue.record("Unpaired client could still inspect a receipt")
        } catch ServerError.response(401,_) {}
        let localVote = FileCopyRequest.approve(workspace:workspace,id:ownID,approval:try #require(own.review?.approval))
        var localReply = try await submit(localVote,from:local)
        for _ in 0..<100 where localReply.status.running {
            try await Task.sleep(for:.milliseconds(50))
            localReply = try await submit(.status(workspace:workspace,id:ownID),from:local)
        }
        #expect(localReply.status == .verified)
        #expect(try Data(contentsOf:copies.appending(path:independent.name)) == sample)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath:copies.path)) == [reverse.name,independent.name])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath:root.path)) == [other.lastPathComponent,forward.name,race.name])
        #expect(try Data(contentsOf:original) == sample)
        #expect(try Data(contentsOf:other) == different)
    }
}
#endif

#if DEBUG
import AidesCore
import Foundation
import Synchronization
import Testing
import Vapor
@testable import AidesServer

/// Both clients are real, isolated subprocesses with their own bearer and
/// loopback TCP connection. Never modify an installed host or its keyring.
struct CenterPairTests {
    private let route = "components/manage"

    private func send(_ client: DecisionPeer, _ action: String, _ fields: [String:CJ] = [:],
                      status: Int = 200) async throws -> CJ {
        var body = fields
        body["action"] = .string(action)
        let result = try await client.send(route,.object(body))
        try #require(result["status"] == .int(status), "Unexpected HTTP status for \(action)")
        return try #require(result["value"])
    }

    /// Uses the actual production routes, unmodified pinned public key and a
    /// previously captured, still valid registry envelope. Only the website
    /// bytes are supplied locally. No registry polling or business calls.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CENTER_SIGNED"] != nil))
    func officialReadOverTwoAuthenticatedSockets() async throws {
        let env = ProcessInfo.processInfo.environment
        let signed = URL(fileURLWithPath:try #require(env["AIDES_CENTER_SIGNED"]))
        let feed = URL(fileURLWithPath:try #require(env["AIDES_CENTER_FEED"]))
        let bytes = try Data(contentsOf:signed)
        let catalog = try OfficialCatalog(bytes,keys:OfficialCatalog.trustedKeys)
        let site = CenterReplay(root:feed)
        let clock = Mutex(Date())
        let store = CenterStore(now:{ clock.withLock { $0 } },fetch:{ try await site.get($0,limit:$1) })
        let f = try await ComponentUpdateTests.Fixture(center:store)
        defer { f.dispose() }
        try await f.service.store.auxiliary { _,tx in try catalog.accept(bytes,in:tx) }
        try await PairedDecisionHTTPTests().exchange(f.service) { first, second, _, id in
            let workspace = try #require(await f.service.store.snapshot().workspaceID)
            let en: [String:CJ] = ["workspaceID":.id(workspace),"kind":.string("index"),"locale":.string("en")]
            let zh = en.merging(["locale":.string("zh")]) { _,new in new }
            async let english = send(first,"center",en)
            async let chinese = send(second,"center",zh)
            let (a,b) = try await (english,chinese)
            try #require(a["catalogRevision"] == .int(catalog.stamp.revision) && b["workspaceID"] == a["workspaceID"])
            let rows = try #require(b["content"]?["entries"]?.list)
            let englishRows = try #require(a["content"]?["entries"]?.list)
            try #require(rows.count == catalog.entries.count && englishRows.count == rows.count)
            let entry = try #require(rows.first(where:{ $0["id"] == .string("weather") }))
            let match = try #require(englishRows.first(where:{ $0["id"] == entry["id"] }))
            #expect(entry["name"] != match["name"])
            let detailHash = try #require(entry["detail"]?["sha256"])
            let picture = try #require(entry["assets"]?["color"]?.list.first)
            let imageHash = try #require(picture["sha256"])
            let image: [String:CJ] = ["workspaceID":.id(workspace),"kind":.string("asset"),"locale":.string("en"),
                                      "asset":.string("color"),"component":.string("weather"),"scale":.int(1),"sha256":imageHash]
            let detail = try await send(second,"center",["locale":.string("zh"),"kind":.string("detail"),
                                                        "component":.string("weather"),"sha256":detailHash])
            #expect(detail["content"]?["samples"]?.list.count == 3)
            let icon = try await send(first,"center",image)
            let data = try #require(Data(base64Encoded:icon["content"]?.text ?? ""))
            #expect(LocalImport.digest(data) == imageHash.text)
            _ = try await send(second,"center",en.merging(["url":.string("https://example.invalid")]) { _,new in new },status:400)
            // Old clients can keep reading PNGs. Modern peers share the same
            // verified bytes across languages, after each index was authorized.
            let manifest = en.merging(["kind":.string("artworkIndex")]) { _,new in new }
            let other = zh.merging(["kind":.string("artworkIndex")]) { _,new in new }
            guard FileManager.default.fileExists(atPath:feed.appending(path:"component-artwork/v1/index.json").path) else {
                _ = try await send(first,"center",manifest,status:400)
                #expect(try await send(first,"center",image)["cached"] == .bool(true))
                let revoked = try await first.send("devices/" + id.uuidString,method:"DELETE")
                try #require(revoked["status"] == .int(200))
                _ = try await send(second,"center",zh,status:401)
                return
            }
            let mapping = try await send(first,"center",manifest)
            let peer = try await send(second,"center",other)
            try #require(mapping["catalogRevision"] == a["catalogRevision"] && peer["workspaceID"] == a["workspaceID"])
            let files = try CenterArtworkIndex(try #require(mapping["content"]))
            let queries = try [1,2].map { scale -> [String:CJ] in
                let name = "illustration"
                let picture = try #require(entry["assets"]?[name]?.list.first { $0["scale"] == .int(scale) })
                let hash = try picture.field("sha256")
                let mapped = try #require(files.file(png:hash,kind:name,scale:scale))
                return ["workspaceID":.id(workspace),"locale":.string("en"),"kind":.string("artworkAsset"),
                        "component":.string("weather"),"asset":.string(name),"scale":.int(scale),
                        "png":.string(hash),"sha256":try #require(mapped["sha256"])]
            }
            let modern = queries[0]
            let chineseAsset = modern.merging(["locale":.string("zh")]) { _,new in new }
            let before = await site.images
            async let one = send(first,"center",modern)
            async let two = send(second,"center",chineseAsset)
            let (left,right) = try await (one,two)
            let buffer = try #require(Data(base64Encoded:left["content"]?.text ?? ""))
            #expect(LocalImport.digest(buffer) == modern["sha256"]?.text)
            #expect(left["content"] == right["content"])
            #expect(try await send(first,"center",modern)["cached"] == .bool(true))
            #expect(await site.images == before + 1)
            for key in ["workspaceID","png","sha256","url"] {
                var invalid = modern
                invalid[key] = key == "workspaceID" ? .id(UUID()) : .string("wrong")
                _ = try await send(second,"center",invalid,status:400)
            }

            // Revoke a device while an uncached WebP is being fetched. The
            // late response must not reach its socket, even on a retry.
            await site.interceptNextWebP {
                let revoked = try await first.send("devices/" + id.uuidString,method:"DELETE")
                try #require(revoked["status"] == .int(200))
            }
            _ = try await send(second,"center",queries[1],status:401)
            _ = try await send(second,"center",zh,status:401)
            _ = try await send(second,"center",modern,status:401)
            #expect(try await send(first,"center",modern)["cached"] == .bool(true))

            // Disable only the derived representation, without changing the
            // signed catalog or the original art. A cached WebP cannot override it.
            await site.disableWebP()
            clock.withLock { $0.addTimeInterval(301) }
            _ = try await send(first,"center",en)
            let restored = try await send(first,"center",manifest)
            #expect(restored["content"]?["entries"] == .array([]))
            _ = try await send(first,"center",modern,status:400)
            var fallback = modern
            fallback["kind"] = .string("asset")
            fallback["sha256"] = fallback.removeValue(forKey:"png")
            let png = try await send(first,"center",fallback)
            let bytes = try #require(Data(base64Encoded:png["content"]?.text ?? ""))
            #expect(LocalImport.digest(bytes) == modern["png"]?.text)
            #expect(try await send(first,"center",image)["cached"] == .bool(true))
            #expect(try await send(first,"catalog")["installations"] == .array([]))
            print("Center HTTP: signed revision \(catalog.stamp.revision), \(rows.count) EN/ZH, 3 samples, \(data.count)-byte icon, revoked 401")
        }
    }

    /// Inject only the synthetic distribution for network-dependent operations.
    /// The rest of the requests use the registered production responder.
    private func withMirror(_ f: ComponentUpdateTests.Fixture, reverse: Bool,
                            test: (DecisionPeer,DecisionPeer,UUID,DecisionPeer) async throws -> Void) async throws {
        let app = try await Application.make(.testing)
        configureRoutes(app,service:f.service)
        do {
            let prior = try #require(app.routes.all.first(where: { $0.description == "POST /api/v1/components/manage" }))
            app.routes.all.removeAll { $0 === prior }
            app.on(.POST,"api","v1","components","manage",body:.collect(maxSize:"20mb")) { request in
                let input = try decode(CJ.self,request)
                guard ["index","updates","install"].contains(input["action"]?.text ?? "") else {
                    return try await prior.responder.respond(to:request).get()
                }
                let device = try await f.service.authenticatedDevice(request)
                do {
                    return try await json(f.gateway.manage(input,device:device,service:f.service,distribution:f.distribution))
                } catch let error as Abort { throw error }
                catch { throw Abort(.badRequest) }
            }
            try await app.server.start(address:.hostname("127.0.0.1",port:0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let first = try DecisionPeer(port:port), second = try DecisionPeer(port:port), third = try DecisionPeer(port:port)
            do {
                let a = try await first.pair(f.service,"Desktop")
                let b = try await second.pair(f.service,"Desktop")
                let c = try await third.pair(f.service,"Desktop")
                try #require(Set([a, b, c]).count == 3)
                if reverse { try await test(second, first, a, third) }
                else { try await test(first, second, b, third) }
            } catch {
                await first.stop()
                await second.stop()
                await third.stop()
                throw error
            }
            await first.stop()
            await second.stop()
            await third.stop()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        await app.server.shutdown()
        try await app.asyncShutdown()
    }

    @Test(arguments: [false, true])
    func mirroredInstallMembershipUpdateRecoveryAndRevocation(reverse: Bool) async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        try await withMirror(f, reverse: reverse) { first,second,peer,third in
            let index = try await send(first,"index",["hostCapabilities":HostCapability.advertisement])
            let entry = try #require(index["entries"]?.list.first)
            let workspace = try #require(index["workspaceID"])
            try #require(index["centerVersion"] == .int(1) && index["artworkVersion"] == .int(1))
            var choice: [String:CJ] = ["delivery":.string("registry"),"catalogEntry":entry,
                                       "hostCapabilities":HostCapability.advertisement]
            for key in ["workspaceID","deviceID","catalogRevision","registryVersion","revision"] { choice[key] = index[key] }
            // Another device cannot submit the first device's review.
            _ = try await send(second,"install",choice,status:400)
            #expect(try await send(first,"catalog")["installations"] == .array([]))
            _ = try await send(first,"install",choice) // simulate a discarded receipt
            let installed = try await send(second,"catalog")
            let item = try #require(installed["installations"]?.list.first)
            let id = try #require(item["id"])
            let generation = try #require(item["generation"])
            #expect(item["memberAreas"] == .array([]) && item["official"] == .bool(true))
            #expect(installed["installations"]?.list.count == 1 && installed["bindings"] == .array([]))
            _ = try await send(first,"install",choice,status:409)

            var member: [String:CJ] = ["workspaceID":workspace,"area":.id(f.area.id),
                                       "installation":id,"generation":generation]
            member["revision"] = installed["revision"]
            _ = try await send(second,"join",member)
            let joined = try await send(first,"catalog")
            try #require(joined["installations"]?.list.first?["memberAreas"] == .array([.id(f.area.id)]))
            try #require(joined["componentsAlwaysOn"] == .int(1) && joined["componentPause"] == nil)
            for enabled in [false, true] {
                var action = member
                action["revision"] = joined["revision"]
                action["enabled"] = .bool(enabled)
                _ = try await send(second,"componentEnabled",action,status:409)
                action["installation"] = nil
                action["generation"] = nil
                _ = try await send(first,"areaEnabled",action,status:409)
                let unchanged = try await send(third,"catalog")
                #expect(unchanged["revision"] == joined["revision"])
                #expect(unchanged["installations"] == joined["installations"])
            }
            let fresh = ["workspaceID":workspace,"fresh":CJ.bool(true)]
            try await f.remote.publish("1.0.1")
            await f.remote.truncateDownload()
            let failed = try await send(second,"updates",fresh)
            #expect(failed["updates"]?.list.first?["status"] == .string("unavailable"))
            #expect(try await send(first,"catalog")["installations"]?.list.first?["generation"] == generation)
            await f.remote.truncateDownload(false)
            let recovered = try await send(first,"updates",fresh)
            try #require(recovered["updates"]?.list.first?["status"] == .string("installed"))
            let after = try await send(second,"catalog")
            let updated = try #require(after["installations"]?.list.first)
            try #require(updated["id"] == id && updated["generation"] != generation)
            #expect(updated["manifest"]?["version"] == .string("1.0.1"))
            #expect(updated["memberAreas"] == .array([.id(f.area.id)]))
            #expect(updated["pausedMemberAreas"] == .array([]) && updated["pausedComponentAreas"] == .array([]))
            member["revision"] = after["revision"]
            _ = try await send(second,"leave",member,status:409)
            member["generation"] = updated["generation"]
            _ = try await send(second,"leave",member)
            let removed = try await send(first,"catalog")
            #expect(removed["installations"]?.list.first?["memberAreas"] == .array([]))
            let observer = try await send(third,"catalog")
            #expect(observer["revision"] == removed["revision"])
            #expect(observer["installations"]?.list.first?["generation"] == updated["generation"])
            let revoked = try await first.send("devices/" + peer.uuidString,method:"DELETE")
            try #require(revoked["status"] == .int(200))
            _ = try await send(second,"updates",fresh,status:401)
            _ = try await send(second,"catalog",status:401)
            #expect(try await send(first,"catalog")["installations"]?.list.count == 1)
            let current = try await send(third,"revision")
            let uninstall: [String:CJ] = ["installation":id, "revision":try #require(current["revision"])]
            _ = try await send(second,"uninstall",uninstall,status:401)
            _ = try await send(third,"uninstall",uninstall)
            _ = try await send(first,"uninstall",uninstall,status:409)
            #expect(try await send(first,"catalog")["installations"] == .array([]))
            print("Center HTTP: synthetic signed 1.0.0 → truncated update retained generation → explicit retry 1.0.1, stale membership 409, revoked 401")
        }
    }
}
#endif

import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesServer

private actor ArtworkMirror {
    private var responses = [String:ServiceResponse]()
    private var beforeFetch = [String:@Sendable () async throws -> Void]()
    private(set) var requests = [String]()

    func serve(_ path: String, _ data: Data, mime: String = "application/json", status: Int = 200) {
        responses[path] = ServiceResponse(status:status, headers:["content-type":mime], body:data)
    }

    func delay(_ path: String, action: @escaping @Sendable () async throws -> Void) {
        beforeFetch[path] = action
    }

    func fetch(_ url: URL, limit: Int) async throws -> ServiceResponse {
        guard url.absoluteString == "https://aides.dev" + url.path, let value = responses[url.path] else {
            throw URLError(.badURL)
        }
        requests.append(url.path)
        if let action = beforeFetch.removeValue(forKey:url.path) { try await action() }
        return value
    }
}

struct CenterArtworkStoreTests {
    private let site = ArtworkMirror()
    private let center = "/component-center/v1/en/index.json"
    private let artwork = "/component-artwork/v1/index.json"

    private func vectors() throws -> CJ {
        let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentArtwork/vectors.json")
        return try JSONDecoder().decode(CJ.self, from:Data(contentsOf:path))
    }

    @Test func manifestBindingAndProjection() throws {
        let fixture = try vectors()
        let valid = try CenterArtworkIndex(data:Data(fixture.field("valid").utf8))
        for locale in ["en","zh"] {
            let source = Data(try #require(fixture["center"]?[locale]?.stringValue).utf8)
            let digest = LocalImport.digest(source)
            let raw = try CenterDocuments.decode(source,locale:locale)
            let visible = try CenterDocuments.index(raw,signed:try #require(raw["entries"]?.list))
            let hidden = try CenterDocuments.index(raw,signed:[])
            #expect(try valid.project(locale:locale,digest:digest,index:visible) == valid.content)
            #expect(try valid.project(locale:locale,digest:digest,index:hidden)["entries"] == .array([]))
            for item in try #require(fixture["mismatch"]?.list) {
                let mismatch = try CenterArtworkIndex(data:Data(item.field("json").utf8))
                if item["name"] == .string("stale-center") {
                    #expect(throws:(any Error).self) { try mismatch.project(locale:locale,digest:digest,index:visible) }
                } else {
                    #expect(try mismatch.project(locale:locale,digest:digest,index:visible)["entries"] == .array([]))
                }
            }
        }
    }

    private struct Sample {
        let index: Data
        let manifest: Data
        let mapping: CJ
        let query: CJ
        let path: String
        let image: Data
    }

    private func sample(_ signed: CJ) throws -> Sample {
        let fixture = try vectors()
        let bytes = Data(try #require(fixture["center"]?["en"]?.stringValue).utf8)
        var raw = try #require(try CenterDocuments.decode(bytes,locale:"en").objectValue)
        var row = try #require(raw["entries"]?.list.first?.objectValue)
        for field in CenterDocuments.identity { row[field] = signed[field] }
        raw["entries"] = .array([.object(row)])
        let index = try JSONEncoder().encode(CJ.object(raw))
        let manifest = Data(try fixture.field("valid").replacingOccurrences(
            of:LocalImport.digest(bytes),with:LocalImport.digest(index)).utf8)
        let mapping = try CenterArtworkIndex(data:manifest).content
        let file = try #require(mapping["entries"]?.list.first)
        let digest = try file.field("sha256")
        let image = try #require(Data(base64Encoded:fixture["files"]?[digest]?.text ?? ""))
        let query = CJ.object(["action":.string("center"),"kind":.string("artworkAsset"),"locale":.string("en"),
                               "component":try #require(signed["id"]),"asset":try #require(file["kind"]),
                               "scale":try #require(file["scale"]),"png":try #require(file["png"]),"sha256":.string(digest)])
        return Sample(index:index,manifest:manifest,mapping:mapping,query:query,
                      path:"/component-artwork/v1/assets/" + digest + ".webp",image:image)
    }

    @Test func bytesCacheExpiryAndIndexReplacement() async throws {
        let remote = MockReleaseSource()
        try await remote.publish()
        let signed = try await OfficialCatalog(remote.fetch(OfficialCatalog.url),
            keys:["test":remote.key.publicKey.rawRepresentation.base64EncodedString()])
        let sample = try sample(try #require(signed.entries.first))
        let clock = Mutex(Date())
        let store = CenterStore(now:{ clock.withLock { $0 } }, fetch:{ try await site.fetch($0,limit:$1) })
        await site.serve(center,sample.index)
        await site.serve(artwork,sample.manifest)
        let old = try await store.index(locale:"en",catalog:signed)
        let result = try await store.artworkIndex(locale:"en",stamp:signed.stamp)
        #expect(result.content == sample.mapping)
        #expect(try await store.artworkIndex(locale:"en",stamp:signed.stamp).cached)
        #expect(await site.requests == [center,artwork])

        @Sendable func asset() async throws -> CenterStore.Reply {
            try await store.resource(sample.query,locale:"en",stamp:signed.stamp)
        }
        var corrupt = sample.image
        corrupt[25] ^= 1
        for (mime,status,data) in [("image/png",200,sample.image),("image/webp",301,sample.image),
                                   ("image/webp",200,corrupt),("image/webp",200,sample.image.dropLast())] {
            await site.serve(sample.path,data,mime:mime,status:status)
            await #expect(throws:(any Error).self) { try await asset() }
        }
        await site.serve(sample.path,sample.image,mime:"image/webp")
        clock.withLock { $0.addTimeInterval(301) }
        var empty = try #require(sample.mapping.objectValue)
        empty["entries"] = .array([])
        await site.serve(artwork,try JSONEncoder().encode(CJ.object(empty)))
        await site.delay(sample.path) { _ = try await store.artworkIndex(locale:"en",stamp:signed.stamp) }
        await #expect(throws:(any Error).self) { try await asset() }
        #expect(throws:(any Error).self) { try result.validate() }
        await #expect(throws:(any Error).self) { try await asset() }
        clock.withLock { $0.addTimeInterval(301) }
        await site.serve(artwork,sample.manifest)
        _ = try await store.artworkIndex(locale:"en",stamp:signed.stamp)
        await #expect(throws:(any Error).self) {
            try await store.resource(sample.query,locale:"en",stamp:signed.stamp) {
                clock.withLock { $0 = signed.expiresAt }
            }
        }
        clock.withLock { $0 = Date.now.addingTimeInterval(602) }
        let restored = try await asset()
        #expect(!restored.cached && restored.content == .string(sample.image.base64EncodedString()))
        let hit = try await asset()
        #expect(hit.cached)
        clock.withLock { $0 = signed.expiresAt }
        let before = await site.requests
        await #expect(throws:(any Error).self) { try await asset() }
        await #expect(throws:(any Error).self) { try await store.artworkIndex(locale:"en",stamp:signed.stamp) }
        await #expect(throws:(any Error).self) { try await store.index(locale:"en",catalog:signed) }
        #expect(await site.requests == before)
        #expect(throws:(any Error).self) { try hit.validate() }

        clock.withLock { $0 = Date.now.addingTimeInterval(1000) }
        await site.serve(artwork,Data(),status:404)
        await #expect(throws:(any Error).self) { try await store.artworkIndex(locale:"en",stamp:signed.stamp) }
        await #expect(throws:(any Error).self) { try await asset() }
        await site.serve(artwork,sample.manifest)
        _ = try await store.artworkIndex(locale:"en",stamp:signed.stamp)
        let prior = try await asset()
        await site.serve(center,sample.index + Data([10]))
        _ = try await store.index(locale:"en",catalog:signed)
        #expect(throws:(any Error).self) { try old.validate() }
        #expect(throws:(any Error).self) { try prior.validate() }
        await #expect(throws:(any Error).self) { try await asset() }
    }
}

extension CenterArtworkStoreTests {
    @Test func routeRejectsInjectedInputsAndRevocationBeforeCacheWrite() async throws {
        let fixture = try await ComponentUpdateTests.Fixture(center:.init(fetch:{ try await site.fetch($0,limit:$1) }))
        defer { fixture.dispose() }
        try await fixture.remote.publish()
        let official = try await fixture.perform("index")
        #expect(official["centerVersion"] == .int(1) && official["artworkVersion"] == .int(1))
        let workspace = try #require(official["workspaceID"])
        let sample = try sample(try #require(official["entries"]?.list.first))
        await site.serve(center,sample.index)
        await site.serve(artwork,sample.manifest)
        await site.serve(sample.path,sample.image,mime:"image/webp")

        @Sendable func read(_ query: CJ, device: UUID? = nil) async throws -> CJ {
            try await fixture.gateway.manage(query,device:device ?? fixture.device.id,
                service:fixture.service,distribution:fixture.distribution)
        }
        func request(_ kind: String, _ extra: [String:CJ] = [:]) -> CJ {
            let fields: [String:CJ] = ["action":.string("center"),"kind":.string(kind),"locale":.string("en"),
                                      "workspaceID":workspace]
            return .object(fields.merging(extra) { _,value in value })
        }
        let fields = try #require(sample.query.objectValue)
        let image = request("artworkAsset",fields)
        await #expect(throws:(any Error).self) { try await read(request("artworkIndex")) }
        await #expect(throws:(any Error).self) { try await read(request("artworkIndex",["url":.string("https://example.invalid")])) }
        await #expect(throws:(any Error).self) { try await read(sample.query) }
        #expect(await site.requests.isEmpty)
        _ = try await read(request("index"))
        let index = try await read(request("artworkIndex"))
        #expect(index["content"] == sample.mapping && index["workspaceID"] == workspace)
        #expect(index["catalogRevision"] == official["catalogRevision"])
        for key in ["component","asset","scale","sha256","png","path","url","role","workspaceID"] {
            var bad = fields
            bad[key] = .string("untrusted")
            let query = request("artworkAsset",bad)
            await #expect(throws:(any Error).self) { try await read(query) }
        }
        #expect(await site.requests == [center,artwork])

        let peer = try await fixture.service.pair(code:fixture.service.host.createInvite(),name:"Other")
        await site.delay(sample.path) {
            _ = try await fixture.service.revoke(peer.deviceID,deviceID:fixture.device.id)
        }
        await #expect(throws:(any Error).self) { try await read(image,device:peer.deviceID) }
        #expect(try await read(image)["cached"] == .bool(false))
        #expect(try await read(image)["cached"] == .bool(true))
        #expect(await site.requests == [center,artwork,sample.path,sample.path])
        await #expect(throws:(any Error).self) { try await read(image,device:peer.deviceID) }
        try await fixture.remote.publish(withdrawn:true)
        _ = try await fixture.perform("index")
        await #expect(throws:(any Error).self) { try await read(image) }
        #expect(await site.requests.count == 4)
    }
}

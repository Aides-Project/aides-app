import AidesCore
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import AidesServer

private actor CenterMirror {
    private var fixtures = [String:ServiceResponse]()
    private(set) var requests = [URL]()
    private(set) var total = 0
    private(set) var active = 0
    private(set) var peak = 0
    private var hook: (@Sendable () async throws -> Void)?
    func beforeReply(_ action: @escaping @Sendable () async throws -> Void) { hook = action }
    func serve(_ path: String, bytes: Data, status: Int = 200, mime: String = "application/json; charset=utf-8") {
        fixtures[path] = ServiceResponse(status:status, headers:["content-type":mime], body:bytes)
    }
    func get(_ url: URL, limit: Int) async throws -> ServiceResponse {
        requests.append(url)
        active += 1
        peak = max(peak,active)
        defer { active -= 1 }
        guard let reply = fixtures[url.path] else { throw URLError(.resourceUnavailable) }
        if let hook { self.hook = nil; try await hook() }
        try await Task.sleep(for:.milliseconds(12))
        total += reply.body.count
        return reply
    }
}

struct ComponentCenterTests {
    typealias Fixture = ComponentUpdateTests.Fixture
    private let indexPath = "/component-center/v1/en/index.json"
    private let png = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAABgAAAAYCAAAAADFHGIkAAAAD0lEQVR4nGNgGAWjgPoAAAJYAAGgxYwDAAAAAElFTkSuQmCC")!

    private func request(_ kind: String, _ fields: [String:CJ] = [:]) -> CJ {
        .object(["action":.string("center"),"kind":.string(kind),"locale":.string("en")].merging(fields) { _,new in new })
    }

    private func read(_ f: Fixture, _ request: CJ, as device: UUID? = nil) async throws -> CJ {
        try await f.gateway.manage(request, device:device ?? f.device.id, service:f.service, distribution:f.distribution)
    }

    private func asset(_ data: Data) -> CJ {
        let hash = LocalImport.digest(data)
        return .object(["path":.string("/component-center/v1/assets/" + hash + ".png"),
                        "bytes":.int(data.count), "sha256":.string(hash), "width":.int(24), "height":.int(24), "scale":.int(1)])
    }
    private func image(_ data: Data) -> CJ {
        request("asset",["component":.string("writing"),"asset":.string("mono"),"scale":.int(1),
                         "sha256":.string(LocalImport.digest(data))])
    }

    private func row(_ entry: CJ) -> [String:CJ] {
        var result: [String:CJ] = ["name":.string("Writer"), "summary":.string("A draft"), "englishName":.string("Writer"),
                                 "keywords":.array([]), "assets":.object(["mono":.array([asset(png)])])]
        for key in CenterDocuments.identity { result[key] = entry[key] }
        return result
    }

    private func index(_ rows: [CJ], locale: String = "en") -> CJ {
        let ids = CJ.array([.string("writing"),.string("pending"),.string("writing")])
        let topic = CJ.object(["id":.string("work"),"title":.string("Work"),"tint":.string("blue"),
                               "imageID":.string("pending"),"members":ids])
        return .object(["schemaVersion":.int(1),"locale":.string(locale),"entries":.array(rows),"daily":ids,
                        "topics":.array([topic]),"features":.array([.object(["id":.string("pending"),
                            "title":.string("Pending"),"subtitle":.string("Pending")])])])
    }

    @Test func identityStrictProjectionAndSafeDegradation() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        try await f.remote.publish()
        let entry = try #require(try await f.perform("index")["entries"]?.list.first)
        var valid = row(entry)
        for key in CenterDocuments.identity + ["name"] {
            var bad = valid
            bad[key] = key == "name" ? .string("<script>bad()</script>") : .string("wrong")
            let result = try CenterDocuments.index(index([.object(bad)]),signed:[entry])
            #expect(result["entries"] == .array([]))
            #expect(result["daily"] == .array([]))
            #expect(result["topics"] == .array([]))
        }
        #expect(try CenterDocuments.index(index([.object(valid),.object(valid)]), signed:[entry])["entries"] == .array([]))
        valid["install"] = .string("https://example.invalid")
        var picture = try #require(asset(png).objectValue)
        picture["width"] = .int(Int.max)
        var other = picture
        other["width"] = .int(24)
        other["path"] = .string("/component-center/v1/assets/../private.png")
        valid["assets"] = .object(["mono":.array([.object(picture), .object(other)])])
        let result = try CenterDocuments.index(index([.object(valid)]),signed:[entry])
        let match = try #require(result["entries"]?.list.first)
        #expect(match["install"] == nil && match["assets"]?["mono"] == .array([]))
        #expect(result["features"] == .array([]))
        #expect(result["topics"]?.list.first?["members"] == .array([.string("writing")]))
        #expect(result["topics"]?.list.first?["imageID"] == .string(""))
        for invalid in [#"{"schemaVersion":1,"locale":"en","locale":"en"}"#,
                        #"{"schemaVersion":1,"locale":"en","repositoryID":123.0000000000000001}"#,
                        #"{"schemaVersion":2,"locale":"en"}"#, #"{"schemaVersion":1,"locale":"zh"}"#] {
            #expect(throws:(any Error).self) { try CenterDocuments.decode(Data(invalid.utf8),locale:"en") }
        }
    }

    @Test func pairedReadDeduplicatesAndRejectsUnknownInputsAndWithdrawal() async throws {
        let site = CenterMirror()
        let f = try await Fixture(center:.init(fetch:{ try await site.get($0,limit:$1) }))
        defer { f.dispose() }
        let second = try await f.service.pair(code:f.service.host.createInvite(),name:"Reader")
        try await f.remote.publish()
        let official = try await f.perform("index")
        #expect(official["centerVersion"] == .int(1) && official["checkedAt"]?.stringValue != nil)
        #expect(await site.requests.isEmpty)
        let entry = try #require(official["entries"]?.list.first)
        let source = try JSONEncoder().encode(index([.object(row(entry))]))
        let path = try asset(png).field("path")
        await site.serve(indexPath,bytes:source)
        await site.serve(path,bytes:png,mime:"image/png")
        let invalid = [request("index",["query":.string("personal search")]),request("index",["locale":.string("../")]),
                       request("index",["url":.string("https://example.invalid")]),request("index",["workspaceID":.id(UUID())]),
                       request("asset",["component":.string("writing")]), request("export"), image(png)]
        for bad in invalid {
            await #expect(throws:(any Error).self) { try await read(f,bad) }
        }
        await #expect(throws:(any Error).self) { try await read(f,request("index"),as:UUID()) }
        #expect(await site.requests.isEmpty)
        let before = await f.service.store.snapshot()
        async let one = read(f,request("index"))
        async let two = read(f,request("index"),as:second.deviceID)
        let (a,b) = try await (one,two)
        #expect(a["content"] == b["content"] && a["workspaceID"] == official["workspaceID"])
        #expect(await site.requests.map(\.absoluteString) == ["https://aides.dev" + indexPath])
        #expect(await site.total == source.count)
        #expect(try await read(f,request("index"))["cached"] == .bool(true))
        for key in ["sha256","component","asset","scale","url"] {
            var fields = try #require(image(png).objectValue)
            fields[key] = .string("not-an-asset")
            let bad = CJ.object(fields)
            await #expect(throws:(any Error).self) { try await read(f,bad) }
        }
        async let first = read(f,image(png))
        async let peer = read(f,image(png),as:second.deviceID)
        let (assetA,assetB) = try await (first,peer)
        #expect(assetA["content"] == .string(png.base64EncodedString()) && assetA["content"] == assetB["content"])
        #expect(try await read(f,image(png))["cached"] == .bool(true))
        #expect(await site.requests.map(\.absoluteString) == [indexPath,path].map { "https://aides.dev" + $0 })
        #expect(await site.total == source.count + png.count)
        #expect(await f.remote.requests == [OfficialCatalog.url])
        #expect(await f.service.store.snapshot().contextRevision == before.contextRevision)
        try await f.remote.publish(withdrawn:true)
        try await f.perform("index")
        await #expect(throws:(any Error).self) { try await read(f,image(png)) }
        #expect(try await read(f,request("index"))["content"]?["entries"] == .array([]))
        print("Center initial index \(source.count) bytes, one requested icon \(png.count) bytes, two paired devices")
    }

    @Test func rejectsBadResponsesAndRecoversWithoutAuthorizingARevokedDevice() async throws {
        let site = CenterMirror()
        let clock = Mutex(Date())
        let f = try await Fixture(center:.init(now:{ clock.withLock { $0 } },fetch:{ try await site.get($0,limit:$1) }))
        defer { f.dispose() }
        try await f.remote.publish()
        let entry = try #require(try await f.perform("index")["entries"]?.list.first)
        let source = try JSONEncoder().encode(index([.object(row(entry))]))
        let path = try asset(png).field("path")
        for (status,mime,bytes) in [(302,"application/json",source),(200,"text/html",source),
                                   (200,"application/json",Data(repeating:32,count:CenterDocuments.indexLimit+1))] {
            await site.serve(indexPath,bytes:bytes,status:status,mime:mime)
            await #expect(throws:(any Error).self) { try await read(f,request("index")) }
        }
        await site.serve(indexPath,bytes:source)
        let initial = try await read(f,request("index"))
        clock.withLock { $0.addTimeInterval(301) }
        await site.serve(indexPath,bytes:source,status:503)
        let stale = try await read(f,request("index"))
        #expect(stale["cached"] == .bool(true) && stale["checkedAt"] == initial["checkedAt"])
        await site.serve(indexPath,bytes:source)
        let restored = try await read(f,request("index"))
        #expect(restored["cached"] == .bool(false) && restored["checkedAt"] != initial["checkedAt"])
        var corrupt = png
        corrupt[40] ^= 1
        for (mime,bytes) in [("image/svg+xml",png),("image/png",corrupt),("image/png",png.dropLast())] {
            await site.serve(path,bytes:bytes,mime:mime)
            await #expect(throws:(any Error).self) { try await read(f,image(png)) }
        }
        #expect(throws:(any Error).self) { try CenterArtwork.checkPNG(corrupt,width:24,height:24) }
        #expect(throws:(any Error).self) { try CenterArtwork.checkPNG(png,width:23,height:24) }
        await site.serve(path,bytes:png,mime:"image/png")
        await site.beforeReply { _ = try await f.service.revoke(f.device.id,deviceID:f.device.id) }
        await #expect(throws:(any Error).self) { try await read(f,image(png)) }
        await #expect(throws:(any Error).self) { try await read(f,request("index")) }
    }
}

extension ComponentCenterTests {
    /// Replay the website build against its own registry snapshot. A fresh
    /// throwaway signature exercises the app verifier, not production trust.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CENTER_FEED"] != nil))
    func replayGeneratedDocumentsAcrossBothLanguages() async throws {
        let env = ProcessInfo.processInfo.environment
        let base = URL(fileURLWithPath:try #require(env["AIDES_CENTER_FEED"]))
        let file = URL(fileURLWithPath:try #require(env["AIDES_CENTER_REGISTRY"]))
        let snapshot = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:file))
        let catalog = try #require(snapshot["catalog"])
        let key = Curve25519.Signing.PrivateKey()
        let bytes = try JSONEncoder().encode(catalog)
        let envelope = try JSONEncoder().encode(["keyId":"test","payload":bytes.base64EncodedString(),
                                                  "signature":key.signature(for:bytes).base64EncodedString()])
        let signed = try OfficialCatalog(envelope,keys:["test":key.publicKey.rawRepresentation.base64EncodedString()])
        let site = CenterReplay(root:base)
        let store = CenterStore(fetch:{ try await site.get($0,limit:$1) })
        for locale in ["en","zh"] {
            let json = try await store.index(locale:locale,catalog:signed).content
            let rows = try #require(json["entries"]?.list)
            try #require(rows.count == signed.entries.count && !rows.isEmpty)
            var mapping: CenterArtworkIndex?
            if FileManager.default.fileExists(atPath:base.appending(path:"component-artwork/v1/index.json").path) {
                let manifest = try await store.artworkIndex(locale:locale,stamp:signed.stamp)
                mapping = try CenterArtworkIndex(manifest.content)
            }
            var webps = 0
            var histories = 0
            var pictures = 0
            for row in rows {
                let component = try #require(row["id"])
                let digest = try #require(row["detail"]?["sha256"])
                let detail = request("detail",["component":component,"sha256":digest,"locale":.string(locale)])
                let copy = try await store.resource(detail,locale:locale,stamp:signed.stamp).content
                let history = try #require(copy["history"]?.list)
                let expected = snapshot["presentation"]?[component.text]?["history"]?.list.count
                #expect(expected == history.count)
                histories += history.count
                for name in CenterArtwork.artwork.keys {
                    let images = try #require(row["assets"]?[name]?.list)
                    try #require(images.count == 2)
                    for file in images {
                        let fields: [String:CJ] = ["component":component,"sha256":try #require(file["sha256"]),
                            "scale":try #require(file["scale"]),"asset":.string(name),"locale":.string(locale)]
                        let image = try await store.resource(request("asset",fields),locale:locale,stamp:signed.stamp)
                        let data = try #require(Data(base64Encoded:image.content.text))
                        #expect(LocalImport.digest(data) == fields["sha256"]?.text)
                        pictures += 1
                        let png = try file.field("sha256")
                        let scale = try #require(file["scale"]?.intValue)
                        if let mapped = mapping?.file(png:png,kind:name,scale:scale) {
                            var fields = fields
                            fields["png"] = .string(png)
                            fields["sha256"] = mapped["sha256"]
                            let query = request("artworkAsset",fields)
                            let reply = try await store.resource(query,locale:locale,stamp:signed.stamp)
                            let bytes = try #require(Data(base64Encoded:reply.content.text))
                            #expect(LocalImport.digest(bytes) == mapped["sha256"]?.text)
                            #expect(bytes.count == mapped["bytes"]?.intValue)
                            webps += 1
                        }
                    }
                }
            }
            if let mapping { #expect(webps == mapping.content["entries"]?.list.count) }
            print("Center replay \(locale): \(rows.count) identities, \(histories) history rows, \(pictures) PNGs, \(webps) WebPs")
        }
    }
}

extension ComponentCenterTests {
    @Test func detailLinksParallelLimitEvictionAndCancellation() async throws {
        let site = CenterMirror()
        let f = try await Fixture(center:.init(budget:1,fetch:{ try await site.get($0,limit:$1) }))
        defer { f.dispose() }
        try await f.remote.publish()
        let sample = try #require(try await f.perform("index")["entries"]?.list.first?.objectValue)
        let extra = (0..<6).map { n in
            let name = "sample-\(n)"
            return CJ.object(sample.merging(["id":.string(name),"repositoryID":.int(300+n),
                "repository":.string("Aides-Project/comp-" + name),
                "filename":.string(name + "-1.0.0.zip")]) { _,new in new })
        }
        try await f.remote.publish(additional:extra)
        let entries = try #require(try await f.perform("index")["entries"]?.list)
        var rows = [CJ]()
        var queries = [CJ]()
        for entry in entries {
            let change = CJ.object(["version":.string("1.0.0"),"language":.string("en"),
                "changes":.string("Update"),"minAidesVersion":.string("0.5.0"),
                "releaseURL":.string("https://github.com/Aides-Project/comp-fork/releases/tag/v1.0.0")])
            var detail: [String:CJ] = ["schemaVersion":.int(1),"locale":.string("en"),"usage":.string("Review"),
                "question":.string("Example"),"result":.string("Result"),"samples":.array([]),
                "install":.bool(true),"history":.array([change])]
            for key in CenterDocuments.identity { detail[key] = entry[key] }
            let bytes = try JSONEncoder().encode(CJ.object(detail))
            let digest = LocalImport.digest(bytes)
            let path = "/component-center/v1/details/" + digest + ".json"
            await site.serve(path,bytes:bytes)
            var item = row(entry)
            item["detail"] = .object(["path":.string(path),"sha256":.string(digest),"bytes":.int(bytes.count)])
            rows.append(.object(item))
            let id = try #require(entry["id"])
            queries.append(request("detail",["component":id,"sha256":.string(digest)]))
        }
        await site.serve(indexPath,bytes:try JSONEncoder().encode(index(rows)))
        _ = try await read(f,request("index"))
        try await withThrowingTaskGroup(of:CJ.self) { group in
            for query in queries { group.addTask { try await read(f,query) } }
            for try await reply in group {
                #expect(reply["content"]?["install"] == nil)
                #expect(reply["content"]?["history"]?.list.first?["releaseURL"] == .string(""))
            }
        }
        #expect(await site.peak <= 4)
        #expect(await site.requests.count == queries.count + 1)
        let selected = try #require(queries.first)
        #expect(try await read(f,selected)["cached"] == .bool(false))

        await site.beforeReply { try await Task.sleep(for:.seconds(20)) }
        let pending = Task { try await read(f,selected) }
        for _ in 0..<200 {
            if await site.active > 0 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        #expect(await site.active == 1)
        pending.cancel()
        await #expect(throws:CancellationError.self) { try await pending.value }
        for _ in 0..<200 {
            if await site.active == 0 { break }
            try await Task.sleep(for:.milliseconds(5))
        }
        #expect(await site.active == 0)
        #expect(try await read(f,selected)["cached"] == .bool(false))
    }
}

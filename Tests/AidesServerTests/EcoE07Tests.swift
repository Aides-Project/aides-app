import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesServer

struct EcoE07Tests {
    static let me = "aa000000-0000-4000-8000-000000000001"
    static let album = "bb000000-0000-4000-8000-000000000002"
    static let other = "cc000000-0000-4000-8000-000000000003"
    static let photo = "dd000000-0000-4000-8000-000000000004"
    static let resource = [me,album,other].joined(separator:"/")
    static let date = "2024-02-29T03:04:05.000Z"
    static let hash = Data(repeating:1,count:20).base64EncodedString()

    static func albumInfo(_ id: String, shared: Bool = false, name: String = "Nature", v2: Bool = false) -> CJ {
        let owner: CJ = .object(["user":.object(["id":.string(me)]),"role":.string("owner")])
        return .object(["albumUsers":.array(v2 ? [] : [owner]),"ownerId":.string(me),"id":.string(id),
                        "albumName":.string(name),"updatedAt":.string(date),"shared":.bool(shared),
                        "hasSharedLink":.bool(false)])
    }

    static func asset(visibility: String = "timeline", checksum: String = hash) -> CJ {
        .object(["id":.string(photo),"ownerId":.string(me),"type":.string("IMAGE"),"isTrashed":.bool(false),
                 "fileCreatedAt":.string(date),"updatedAt":.string(date),"checksum":.string(checksum),
                 "visibility":.string(visibility),"isOffline":.bool(false),"originalPath":.string("PRIVATE"),
                 "exifInfo":.object(["location":.string("PRIVATE")]),"people":.array([.string("PRIVATE")])])
    }

    static func response(_ value: CJ) throws -> ServiceResponse {
        .init(status:200,headers:["content-type":"application/json"],body:try JSONEncoder().encode(value))
    }

    static func page(_ items: [CJ], next: CJ = .null) throws -> ServiceResponse {
        try response(.object(["assets":.object(["count":.int(items.count),"items":.array(items),"nextPage":next])]))
    }

    static func api(_ authority: String = "A", send: @escaping ImmichAPI.Exchange) throws -> ImmichAPI {
        try .init(resource:resource,authority:authority,exchange:send)
    }

    @Test func providerVersionAndSubjectFailClosed() async throws {
        for (major,minor) in [(1,99),(2,5),(2,6),(3,2),(4,0)] {
            let api = try Self.api { command,path,query,_ in
                guard case .get = command, query.isEmpty else { throw ComponentAdapterError.invalid }
                if path == ["api","server","version"] {
                    return try Self.response(.object(["major":.int(major),"minor":.int(minor),"patch":.int(0)]))
                }
                if path == ["api","users","me"] { return try Self.response(.object(["id":.string(Self.me)])) }
                #expect(path == ["api","albums",Self.album])
                #expect(query.isEmpty)
                return try Self.response(Self.albumInfo(Self.album))
            }
            if major == 3 || (major == 2 && minor == 6) { #expect(try await api.identify() == major) }
            else { await #expect(throws:ComponentAdapterError.unavailable) { try await api.identify() } }
        }
        let mismatch = try Self.api { _,_,_,_ in
            try Self.response(.object(["major":.int(3),"minor":.int(1),"patch":.int(0),"id":.string(Self.other)]))
        }
        await #expect(throws:ComponentAdapterError.denied) { try await mismatch.identify() }
        let legacy = try Self.api { _,_,query,_ in
            #expect(query == [.init(name:"withoutAssets",value:"true")])
            return try Self.response(Self.albumInfo(Self.album,v2:true))
        }
        #expect(try await legacy.album(Self.album,major:2).writable)
    }

    @Test func dateTagPaginationAndPrivateProjection() async throws {
        let api = try Self.api { command,path,_,_ in
            if case .query(let q) = command {
                #expect(path == ["api","search","metadata"])
                #expect(q["albumIds"] == .array([.string(Self.album)]))
                #expect(q["tagIds"] == .array([.string(Self.other)]))
                #expect(q["withPeople"] == .bool(false))
                #expect(q["withExif"] == .bool(false))
                #expect(q["takenAfter"] == .string("2024-02-29T00:00:00.000Z"))
                #expect(q["takenBefore"] == .string("2024-02-29T23:59:59.999Z"))
                #expect(q["page"] == .int(2))
                return try Self.page([Self.asset()],next:.string("3"))
            }
            return try Self.response(Self.albumInfo(path.last ?? ""))
        }
        let filters = CJ.object(["tag":.string(Self.other),"page":.int(2),
                                 "from":.string("2024-02-29"),"to":.string("2024-02-29")])
        let result = try await api.browse(filters,major:3,agent:false)
        #expect(result["next"] == .int(3))
        let content = try JSONEncoder().encode(result)
        for text in ["PRIVATE",Self.photo,Self.hash] { #expect(content.range(of:Data(text.utf8)) == nil) }
        let row = try #require(result["items"]?.list.first)
        let selected = CJ.object(["resource":.string(Self.resource),"id":try #require(row["id"]),
                                  "version":try #require(row["version"])])
        #expect(try api.resolve(selected).asset.id == Self.photo)
        #expect(throws:ComponentAdapterError.conflict) { try api.resolve(selected,now:.now.addingTimeInterval(301)) }
        let other = try Self.api("B",send:api.exchange)
        #expect(throws:ComponentAdapterError.conflict) { try other.resolve(selected) }
        let renamed = try Self.api { _,_,_,_ in try Self.response(Self.albumInfo(Self.album,name:"Changed")) }
        await #expect(throws:ComponentAdapterError.conflict) { try await renamed.check(api.resolve(selected),major:3) }
        let days = try await api.browse(filters,major:3,agent:true)
        #expect(days == .object(["next":.int(3),"items":.array([.object(["day":.string("2024-02-29")])])]))
    }

    @Test func invalidScopesSharedAlbumsAndRemoteFailures() async throws {
        for id in [Self.me,"x/y",Self.resource + "/extra",Self.me + "/" + Self.me,Self.resource.uppercased()] {
            #expect(throws:(any Error).self) { try ImmichAPI.identifiers(id) }
        }
        for status in [401,403,404,429,500,503] {
            let api = try Self.api { _,_,_,_ in .init(status:status,headers:[:],body:Data()) }
            await #expect(throws:(any Error).self) { try await api.identify() }
        }
        for error in [ServiceTransportError.timeout,.connection] {
            let api = try Self.api { _,_,_,_ in throw error }
            await #expect(throws:error) { try await api.identify() }
        }
        let shared = try Self.api { command,path,_,_ in
            if case .query = command { return try Self.page([Self.asset()]) }
            return try Self.response(Self.albumInfo(path.last ?? "",shared:true))
        }
        let page = try await shared.browse(.object([:]),major:3,agent:false)
        #expect(page["editable"] == .bool(false))
        await #expect(throws:ComponentAdapterError.denied) { try await shared.browse(.object([:]),major:3,agent:true) }
        #expect(throws:ComponentAdapterError.invalid) { try ImmichAPI.day("2023-02-29") }
        for items in [[Self.asset(),Self.asset()],[Self.asset(visibility:"locked")],[CJ.null]] {
            let api = try Self.api { _,_,_,_ in try Self.page(items) }
            await #expect(throws:(any Error).self) { try await api.search(Self.album) }
        }
        let routes = EcoE07.routes
        #expect(routes.filter { $0.callers.contains("agent") }.map(\.operation) == ["metadata"])
        #expect(routes.allSatisfy { $0.scopes.contains("albums.read") && !$0.uses.contains(.cloudModel) })
        #expect(routes.allSatisfy { !$0.callers.contains("widget") && $0.action != "delete" })
    }

    private actor Albums {
        var membership = Set([EcoE07Tests.album])
        var mutations = 0
        func service(_ command: ServiceCommand, path: [String]) throws -> ServiceResponse {
            let id = EcoE07Tests.photo
            switch command {
            case .get: return try EcoE07Tests.response(EcoE07Tests.albumInfo(path.last ?? ""))
            case .query(let args):
                let target = try #require(args["albumIds"]?.list.first?.stringValue)
                return try EcoE07Tests.page(membership.contains(target) ? [EcoE07Tests.asset()] : [])
            case .replace(let body):
                #expect(path == ["api","albums",EcoE07Tests.other,"assets"])
                #expect(body == .object(["ids":.array([.string(id)])]))
                membership.insert(EcoE07Tests.other)
            case .immichRemove(let asset):
                #expect(asset == id)
                #expect(path == ["api","albums",EcoE07Tests.album,"assets"])
                membership.remove(EcoE07Tests.album)
            default: throw ComponentAdapterError.denied
            }
            mutations += 1
            return try EcoE07Tests.response(.array([.object(["id":.string(id),"success":.bool(true)])]))
        }
    }

    @Test func addAndRemoveVerifyOnlyMembership() async throws {
        let albums = Albums()
        let api = try Self.api { command,path,_,_ in try await albums.service(command,path:path) }
        let page = try await api.browse(.object([:]),major:3,agent:false)
        let row = try #require(page["items"]?.list.first)
        let input = CJ.object(["resource":.string(Self.resource),"id":try #require(row["id"]),
                               "version":try #require(row["version"])])
        #expect(try await api.membership(input,major:3,adding:true)["verified"] == .bool(true))
        #expect(try await api.membership(input,major:3,adding:false)["verified"] == .bool(true))
        await #expect(throws:ComponentAdapterError.conflict) { try await api.membership(input,major:3,adding:false) }
        #expect(await albums.membership == [Self.other])
        #expect(await albums.mutations == 2)
    }

    @Test func mediaBoundsAndDuplicateUpload() async throws {
        #expect(throws:ComponentAdapterError.limit) { try ImmichAPI.jpeg(Data(count:ImmichAPI.originalLimit + 1)) }
        #expect(throws:ComponentAdapterError.invalid) { try ImmichAPI.jpeg(Data("not an image".utf8)) }
        let png = try #require(Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let jpeg = try ImmichAPI.jpeg(png)
        #expect(ArtifactFormat.jpeg.accepts(jpeg))
        for duplicate in [true,false] {
            let api = try Self.api { command,path,_,_ in
                if case .immichUpload(let body) = command {
                    #expect(body == jpeg)
                    return try Self.response(.object(["id":.string(Self.photo),"status":.string(duplicate ? "duplicate" : "created")]))
                }
                if path == ["api","albums",Self.album] { return try Self.response(Self.albumInfo(Self.album)) }
                #expect(!duplicate)
                #expect(path == ["api","assets",Self.photo])
                return try Self.response(Self.asset(checksum:Data(SHA256.hash(data:jpeg)).base64EncodedString()))
            }
            #expect(try await api.submit(jpeg,major:3)["duplicate"] == .bool(duplicate))
        }
    }
}

extension EcoE07Tests {
    @Test func savingRequiresBothStorageAndDisplayUntilCommit() throws {
        let download = try #require(EcoE07.routes.first { $0.operation == "download" })
        #expect(download.uses == [.display,.storage])
        let both: Set<DataPurpose> = [.display,.storage]
        let grant = DataPurposeGrant(source:"fixture",expiresAt:.distantFuture,
            platform:both,user:both,resource:both,selection:both,sensitivity:both)
        try EcoE07.requirePurpose(grant,route:download)
        for purpose in [DataPurpose.display,.storage] {
            #expect(throws:ComponentAdapterError.denied) {
                try EcoE07.requirePurpose(grant.restricted(to:[purpose]),route:download)
            }
        }
        let expired = DataPurposeGrant(source:"fixture",expiresAt:.distantPast,
            platform:both,user:both,resource:both,selection:both,sensitivity:both)
        #expect(throws:ComponentAdapterError.denied) { try EcoE07.requirePurpose(expired,route:download) }
        #expect(throws:ComponentAdapterError.denied) { try EcoE07.requirePurpose(nil,route:download) }
    }
}

extension EcoE07Tests {
    @Test func verifyNewAlbumWithoutExtendingScope() async throws {
        let created = "ff000000-0000-4000-8000-000000000006"
        let api = try Self.api { command,path,_,_ in
            switch command {
            case .post(let body):
                #expect(body == .object(["albumName":.string("新相册")]))
                #expect(path == ["api","albums"])
                return try Self.response(.object(["id":.string(created)]))
            case .get:
                #expect(path == ["api","albums",Self.album] || path == ["api","albums",created])
                return try Self.response(Self.albumInfo(path.last ?? "",name:"新相册"))
            default: throw ComponentAdapterError.invalid
            }
        }
        let result = try await api.create(.object(["name":.string("新相册")]),major:3)
        #expect(result["albumID"] == .string(created))
        await #expect(throws:ComponentAdapterError.invalid) { try await api.search(created) }
        #expect(throws:ComponentAdapterError.invalid) { try ImmichAPI.newName(.object([:])) }
        #expect(throws:ComponentAdapterError.invalid) { try ImmichAPI.newName(.object(["name":.bool(true)])) }
        #expect(try ImmichAPI.newName(.object(["name":.string(String(repeating:"长",count:32))])).utf8.count == 96)
        for name in [""," album","album\n",String(repeating:"长",count:33)] {
            #expect(throws:ComponentAdapterError.invalid) { try ImmichAPI.newName(.object(["name":.string(name)])) }
        }
    }

    @Test func onDemandThumbnailUsesOnlyCurrentMembership() async throws {
        let png = try #require(Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let api = try Self.api { command,path,query,limit in
            if case .query = command { return try Self.page([Self.asset()]) }
            if path == ["api","albums",Self.album] { return try Self.response(Self.albumInfo(Self.album)) }
            #expect(path == ["api","assets",Self.photo,"thumbnail"])
            #expect(query == [.init(name:"size",value:"thumbnail")])
            #expect(limit == 2 << 20)
            return .init(status:200,headers:["content-type":"image/png"],body:png)
        }
        let row = try api.row(ImmichAPI.Asset(Self.asset()),source:await api.album(Self.album,major:3),destination:nil)
        let selection = CJ.object(["resource":.string(Self.resource),"id":try #require(row["id"]),
                                   "version":try #require(row["version"])])
        let bytes = try await api.fetch(selection,major:3,thumbnail:true)
        #expect(ArtifactFormat.jpeg.accepts(bytes))
        let removed = try Self.api { command,path,_,_ in
            if case .query = command { return try Self.page([]) }
            #expect(path == ["api","albums",Self.album])
            return try Self.response(Self.albumInfo(Self.album))
        }
        await #expect(throws:ComponentAdapterError.conflict) { try await removed.fetch(selection,major:3,thumbnail:true) }
    }
}

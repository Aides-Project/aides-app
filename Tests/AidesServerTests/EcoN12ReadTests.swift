import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN12ReadTests {
    static let owner = "UC" + String(repeating:"a",count:22)
    static let other = "UC" + String(repeating:"b",count:22)
    static let uploads = "UU" + String(repeating:"b",count:22)
    static func response(_ rows: [CJ], next: String? = nil) throws -> ServiceResponse {
        var fields: [String:CJ] = ["items":.array(rows)]
        if let next { fields["nextPageToken"] = .string(next) }
        return .init(status:200,headers:[:],body:try JSONEncoder().encode(CJ.object(fields)))
    }
    static var mine: CJ { .object(["id":.string(Self.owner)]) }
    static var list: CJ {
        .object(["id":.string("PLstudy"),"etag":.string("r1"),"status":.object(["privacyStatus":.string("private")]),
                 "snippet":.object(["title":.string("Study"),"channelId":.string(Self.owner),
                                    "publishedAt":.string("2026-10-02T01:00:00Z")])])
    }
    static func item(_ id: String, _ pos: Int, playlist: String = "PLstudy", channel: String = owner) -> CJ {
        .object(["id":.string(id),"etag":.string("v1"),"snippet":.object([
            "title":.string("Lecture"),"channelId":.string(channel),"playlistId":.string(playlist),
            "position":.int(pos),"videoOwnerChannelTitle":.string("Professor"),
            "resourceId":.object(["kind":.string("youtube#video"),"videoId":.string("lesson00001")]),
            "publishedAt":.string("2026-10-02T01:00:00Z")])])
    }
    @Test func permissions() {
        #expect(EcoN12.routes.count == 9)
        for route in EcoN12.routes {
            #expect(route.methods == ["oauth"] && route.uses == [.display] && route.requiresResource)
            #expect(route.scopes == (route.action == "read" ? ["read"] : ["read","write"]))
            #expect(route.callers == (route.operation == "uploads" ? ["view","widget"] : ["view"]))
        }
    }

    @Test func repeatedVideosRemainDifferentAcrossPages() async throws {
        let blank = CJ.object(["query":.string("PLstudy")])
        let exchange: YouTubeLibrary.Exchange = { command,path,fields,_ in
            guard case .get = command else { throw ComponentAdapterError.denied }
            switch path {
            case "channels":
                #expect(fields["mine"] == "true")
                return try Self.response([Self.mine])
            case "playlists": return try Self.response([Self.list])
            case "playlistItems":
                #expect(fields["playlistId"] == "PLstudy")
                if fields["pageToken"] == "page2" { return try Self.response([Self.item("second",10)]) }
                return try Self.response([Self.item("first",9)],next:"page2")
            default: throw ComponentAdapterError.invalid
            }
        }
        let first = try await YouTubeLibrary(owner:Self.owner,input:blank,send:exchange).perform("items")
        let page: CJ = .object(["query":.string("PLstudy"),"page":first["next"]!])
        let second = try await YouTubeLibrary(owner:Self.owner,input:page,send:exchange).perform("items")
        #expect(first["items"]?.list.first?["video"] == second["items"]?.list.first?["video"])
        #expect(first["items"]?.list.first?["item"] != second["items"]?.list.first?["item"])
    }

    @Test func widgetNeedsLiveSubscription() async throws {
        let service = YouTubeLibrary(owner:Self.owner,input:.object(["channel":.string(Self.other)]),widget:true) {
            _,path,fields,_ in
            switch path {
            case "channels" where fields["mine"] == "true": return try Self.response([Self.mine])
            case "subscriptions":
                #expect(fields["forChannelId"] == Self.other && fields["mine"] == "true")
                return try Self.response([.object(["id":.string("sub"),"snippet":.object([
                    "title":.string("College"),"publishedAt":.string("2026-10-01T00:00:00Z"),
                    "resourceId":.object(["kind":.string("youtube#channel"),"channelId":.string(Self.other)]),
                    "channelId":.string(Self.owner)])])])
            case "channels":
                #expect(fields["id"] == Self.other)
                return try Self.response([.object(["id":.string(Self.other),"contentDetails":.object([
                    "relatedPlaylists":.object(["uploads":.string(Self.uploads)])])])])
            case "playlistItems":
                #expect(fields["playlistId"] == Self.uploads && fields["maxResults"] == "4")
                return try Self.response([Self.item("one",0,playlist:Self.uploads,channel:Self.other)])
            default: throw ComponentAdapterError.invalid
            }
        }
        let output = try await service.perform("uploads")
        let row = try #require(output["items"]?.list.first)
        #expect(row["title"] == .string("Lecture") && row["version"] == nil && row["item"] == nil)
        await #expect(throws:ComponentAdapterError.denied) { try await service.perform("playlists") }
    }

    @Test func channelSwitchInvalidSourceQuotaAndNetwork() async throws {
        for invalid in ["HL","WL","LL","UUinvalid","PLbad&id=1"] { #expect(!YouTubeLibrary.ordinary(invalid)) }
        let service = YouTubeLibrary(owner:Self.other,input:.object([:])) { _,path,_,_ in
            #expect(path == "channels")
            return try Self.response([Self.mine])
        }
        await #expect(throws:ComponentAdapterError.denied) { try await service.perform("create") }
        let quota = Data(#"{"error":{"errors":[{"reason":"quotaExceeded"}]}}"#.utf8)
        for (status,body,error) in [(403,quota,ComponentAdapterError.limit),(429,Data(),.limit),
            (401,Data(),.denied),(403,Data(),.denied),(503,Data(),.unavailable)] {
            #expect(throws:error) { try YouTubeLibrary.check(.init(status:status,headers:[:],body:body)) }
        }
    }
}

extension EcoN12ReadTests {
    @Test func uploadPaginationIsVisibleInNativeResultAndRejectsLoops() async throws {
        let exchange: YouTubeLibrary.Exchange = { _,path,fields,_ in
            if fields["mine"] == "true" { return try Self.response([Self.mine]) }
            if path == "channels" {
                return try Self.response([.object(["id":.string(Self.owner),"contentDetails":.object([
                    "relatedPlaylists":.object(["uploads":.string(Self.uploads)])])])])
            }
            return try Self.response([Self.item("a",0,playlist:Self.uploads)],next:"x")
        }
        let input: CJ = .object(["channel":.string(Self.owner)])
        let first = try await YouTubeLibrary(owner:Self.owner,input:input,send:exchange).perform("uploads")
        #expect(first["paging"]?.list.first?["next"] == .string("x"))
        let next: CJ = .object(["channel":.string(Self.owner),"page":.string("x")])
        let looping = YouTubeLibrary(owner:Self.owner,input:next,send:exchange)
        await #expect(throws:ComponentAdapterError.invalid) { try await looping.perform("uploads") }
    }
}

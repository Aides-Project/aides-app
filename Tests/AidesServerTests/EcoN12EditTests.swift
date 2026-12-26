import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN12EditTests {
    typealias Sample = EcoN12ReadTests
    actor Tape {
        var writes = 0
        var failRead = false
        var expired = false
        var removed = false
        var moved = false
        func disconnect() { failRead = true }
        func expire() { expired = true }
        func invoke(_ command: ServiceCommand, _ path: String, _ fields: [String:String],
                    _ headers: [String:String]) throws -> ServiceResponse {
            func saved(_ id: String) throws -> ServiceResponse {
                .init(status:200,headers:[:],body:try JSONEncoder().encode(CJ.object(["id":.string(id)])))
            }
            switch (path,command) {
            case ("channels",.get): return try Sample.response([Sample.mine])
            case ("playlists",.get): return try Sample.response([Sample.list])
            case ("playlists",.post(let data)):
                #expect(data["status"]?["privacyStatus"] == .string("private"))
                #expect(data["snippet"]?["title"] == .string("Study"))
                #expect(fields == ["part":"snippet,status"])
                writes += 1
                return try saved("PLstudy")
            case ("videos",.get):
                guard !expired else { return try Sample.response([]) }
                return try Sample.response([.object(["id":.string("lesson00001"),"etag":.string("etag"),
                    "snippet":.object(["title":.string("Lecture"),"channelTitle":.string("Professor")]),
                    "status":.object(["privacyStatus":.string("public"),"uploadStatus":.string("processed")])])])
            case ("playlistItems",.get) where fields["videoId"] != nil:
                #expect(fields["playlistId"] == "PLstudy" && fields["videoId"] == "lesson00001")
                return try Sample.response([Sample.item("one",0)])
            case ("playlistItems",.post(let data)):
                #expect(data["snippet"]?["playlistId"] == .string("PLstudy"))
                #expect(data["snippet"]?["resourceId"]?["videoId"] == .string("lesson00001"))
                writes += 1
                return try saved("two")
            case ("playlistItems",.get):
                if failRead { throw ServiceTransportError.connection }
                #expect(fields["id"] == "two")
                return try Sample.response(removed ? [] : [Sample.item("two",moved ? 0 : 1)])
            case ("playlistItems",.replace(let data)):
                #expect(headers["If-Match"] == "\"v1\"")
                #expect(fields == ["part":"snippet"] && data["id"] == .string("two"))
                #expect(data["snippet"]?["position"] == .int(0))
                moved = true
                writes += 1
                return try saved("two")
            case ("playlistItems",.delete):
                #expect(headers["If-Match"] == "\"v1\"" && fields == ["id":"two"])
                removed = true
                writes += 1
                return .init(status:204,headers:[:],body:Data())
            default: throw ComponentAdapterError.invalid
            }
        }
    }
    func call(_ tape: Tape, _ op: String, _ data: [String:CJ]) async throws -> CJ {
        let api = YouTubeLibrary(owner:Sample.owner,input:.object(data)) { command,path,fields,headers in
            try await tape.invoke(command,path,fields,headers)
        }
        return try await api.perform(op)
    }

    let base: [String:CJ] = ["playlist":.string("PLstudy"),"video":.string("lesson00001")]
    func reviewed(_ tape: Tape) async throws -> [String:CJ] {
        let output = try await call(tape,"preview",base)
        #expect(output["duplicates"] == .string("1") && output["visibility"] == .string("private"))
        var fields = base
        for key in ["preview","duplicates","visibility","revision"] { fields[key] = output[key] }
        return fields
    }

    @Test func createAddReorderRemoveAndCheckEachReceipt() async throws {
        let tape = Tape()
        let list = try await call(tape,"create",["title":.string("Study")])
        #expect(list["items"]?.list.first?["playlist"] == .string("PLstudy"))
        var fields = try await reviewed(tape)
        let added = try await call(tape,"add",fields)
        #expect(added["items"]?.list.first?["item"] == .string("two"))
        fields["preview"] = nil
        fields["duplicates"] = nil
        for key in ["item","version","position"] { fields[key] = added["items"]?.list.first?[key] }
        fields["destination"] = .string("0")
        let moved = try await call(tape,"move",fields)
        #expect(moved["items"]?.list.first?["position"] == .string("0"))
        fields["destination"] = nil
        await #expect(throws:ComponentAdapterError.conflict) { try await call(tape,"remove",fields) }
        fields["position"] = .string("0")
        let removed = try await call(tape,"remove",fields)
        #expect(removed["items"]?.list.first?["item"] == .string("two"))
        #expect(await tape.writes == 4)
    }

    @Test func refusalInvalidatedPreviewAndPartialSuccessNeverReplay() async throws {
        let tape = Tape()
        var fields = try await reviewed(tape)
        fields["duplicates"] = .string("0")
        await #expect(throws:ComponentAdapterError.conflict) { try await call(tape,"add",fields) }
        fields["duplicates"] = .string("1")
        await tape.disconnect()
        await #expect(throws:ServiceTransportError.connection) { try await call(tape,"add",fields) }
        #expect(await tape.writes == 1)
        await tape.expire()
        await #expect(throws:ComponentAdapterError.unavailable) { try await call(tape,"add",fields) }
        #expect(await tape.writes == 1)
    }
}

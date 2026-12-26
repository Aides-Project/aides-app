import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor ZoteroRecording {
    var replies: [ServiceResponse]
    var requests = [(method:String, path:[String], body:CJ, headers:[String:String])]()

    init(_ replies: [ServiceResponse]) { self.replies = replies }

    func send(_ command: ServiceCommand, _ path: [String], _ headers: [String:String]) throws -> ServiceResponse {
        let plan = try command.prepare(on: ServiceEndpoint(official:EcoN02.origin),path:path,
            action:path.last == "items" ? "create" : "update",headers:headers,profile:"zotero")
        let body = try plan.body.map { try JSONDecoder().decode(CJ.self,from:$0) } ?? .null
        requests.append((plan.method,path,body,plan.headers))
        guard !replies.isEmpty else { throw ServiceTransportError.timeout }
        return replies.removeFirst()
    }
}

struct EcoN02WriteTests {
    typealias Samples = EcoN02ReadTests
    let collection = CJ.object(["key":.string("CDEF2345"),"version":.int(2),
        "library":.object(["type":.string("user"),"id":.int(17)]),
        "data":.object(["key":.string("CDEF2345"),"version":.int(2),"name":.string("Reading")])])

    @Test func duplicateThenExplicitMembershipOnly() async throws {
        let duplicate = try Samples.api(["title":.string("Other title"),"doi":.string("10.1234/ex")]) { cmd,_,_,_ in
            guard case .get = cmd else { throw ComponentAdapterError.denied }
            return try Samples.response(.array([Samples.row()]))
        }
        let existing = try await duplicate.add(event:UUID())
        #expect(existing["status"] == .string("duplicate"))
        let calls = try ZoteroRecording([Samples.response(.array([Samples.row()])),Samples.response(collection),
            ServiceResponse(status:204,headers:[:],body:Data()),
            Samples.response(.array([Samples.row(version:4,collections:["CDEF2345"])]),version:4)])
        let api = try Samples.api(["id":.string("ABCD2345"),"version":.string("3"),"collection":.string("CDEF2345")]) {
            cmd,path,_,headers in try await calls.send(cmd,path,headers)
        }
        let response = try await api.edit()
        #expect(response["status"] == .string("updated"))
        let recorded = await calls.requests
        #expect(recorded.map(\.method) == ["GET","GET","PATCH","GET"])
        #expect(recorded[2].headers["if-unmodified-since-version"] == "3")
        #expect(recorded[2].body == .object(["collections":.array([.string("CDEF2345")])]))
    }

    @Test func conflictReadsFreshCopyWithoutReplay() async throws {
        let calls = try ZoteroRecording([Samples.response(.array([Samples.row()])),
            ServiceResponse(status:412,headers:[:],body:Data()),
            Samples.response(.array([Samples.row(version:4,title:"Remote")]),version:4)])
        let api = try Samples.api(["id":.string("ABCD2345"),"version":.string("3"),"title":.string("Draft")]) {
            cmd,path,_,headers in try await calls.send(cmd,path,headers)
        }
        let result = try await api.edit()
        #expect(result["items"]?.list.first?["title"] == .string("Remote"))
        #expect(result["status"] == .string("conflict"))
        #expect(api.input["title"] == .string("Draft"))
        #expect(await calls.requests.map(\.method) == ["GET","PATCH","GET"])
    }

    @Test func batchReportsPerItemAndHonorsUnknownReadback() async throws {
        let receipt = CJ.object(["successful":.object(["0":.object(["key":.string("ABCD2345")])]),
                                 "failed":.object(["1":.object(["code":.int(400)])])])
        var data = Self.Samples.row(doi:"")["data"]?.objectValue ?? [:]
        data["creators"] = .array([])
        var row = Self.Samples.row(doi:"").objectValue ?? [:]
        row["data"] = .object(data)
        let readback = try Samples.response(.array([.object(row)]))
        for check in [true,false] {
            let calls = try ZoteroRecording([Samples.response(receipt)] + (check ? [readback] : []))
            let api = try Samples.api(["title":.string("Paper"),"title2":.string("Other")]) {
                cmd,path,_,headers in try await calls.send(cmd,path,headers)
            }
            let id = UUID()
            let result = try await api.add(event:id)
            #expect(result["status"] == .string("partial"))
            #expect(result["items"]?.list.first?["outcome"] == .string(check ? "created" : "unknown"))
            #expect(result["items"]?.list.last?["code"] == .int(400))
            let recorded = await calls.requests
            #expect(recorded.map(\.method) == ["POST","GET"])
            #expect(recorded[0].body.list.count == 2)
            #expect(recorded[0].headers["zotero-write-token"] == id.uuidString.lowercased().replacingOccurrences(of:"-",with:""))
        }
    }
}

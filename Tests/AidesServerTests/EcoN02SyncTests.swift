import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN02SyncTests {
    typealias Samples = EcoN02ReadTests

    @Test func deltaIncludesTrashAndPermanentDeletions() async throws {
        let api = try Samples.api([:]) { _,path,query,_ in
            #expect(query.contains(.init(name:"since",value:"4")))
            if path.last == "deleted" {
                return try Samples.response(.object(["items":.array([.string("ABCD2346")])]),version:8)
            }
            #expect(query.contains(.init(name:"includeTrashed",value:"1")))
            return try Samples.response(.array([Samples.row(version:7,deleted:true),Samples.row("ABCD2347",version:8)]),
                                        version:8,total:2)
        }
        var checkpoint = SyncCheckpoint(lock:"isolated",queryVersion:ZoteroAPI.queryVersion,mode:.delta,selector:"users/17")
        try checkpoint.accept(.page([.versioned("ABCD2345",.object([:]),revision:3),
                                     .versioned("ABCD2346",.object([:]),revision:4)],next:nil,baseline:"4"))
        try checkpoint.publish()
        let delta = try await api.delta(checkpoint.cursor)
        try checkpoint.accept(delta)
        #expect(checkpoint.committed?.token == "4")
        try checkpoint.publish()
        #expect(checkpoint.committed?.token == "8")
        #expect(checkpoint.committed?.rows.count == 1)
        #expect(checkpoint.committed?.rows["ABCD2347"]?["version"] == .string("8"))
        #expect(checkpoint.committed?.revisions?["ABCD2345"] == 7)
        #expect(checkpoint.committed?.revisions?["ABCD2346"] == 8)
    }

    @Test func changedWatermarkStopsCommit() async throws {
        let api = try Samples.api([:]) { _,path,_,_ in
            if path.last == "deleted" { return try Samples.response(.object(["items":.array([])]),version:8) }
            return try Samples.response(.array([]),version:7,total:0)
        }
        await #expect(throws: ComponentAdapterError.conflict) { try await api.delta(.init(baseline:"4",next:nil)) }
        await #expect(throws: ComponentAdapterError.conflict) { try await api.delta(.init(baseline:"4",next:"6:100")) }
    }

    @Test func leastPrivilegeRoutes() {
        let routes = Dictionary(uniqueKeysWithValues: EcoN02.routes.map { ($0.operation,$0) })
        #expect(routes["cached"]?.uses == [.display,.index])
        #expect(routes["refresh"]?.uses == [.display,.index,.storage,.automation])
        #expect(routes["attachments"]?.callers == ["view"])
        #expect(routes["notes"]?.scopes == ["library.read","notes.read"])
        #expect(routes["edit"]?.scopes == ["library.read","library.write"])
        #expect(routes.values.filter { $0.operation.hasPrefix("public") }.allSatisfy {
            $0.action == "read" && $0.scopes.isEmpty && $0.methods.isEmpty
        })
    }
}

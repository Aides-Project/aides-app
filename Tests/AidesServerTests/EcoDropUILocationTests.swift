import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoDropUILocationTests {
    private let stamp = String(repeating:"a",count:64)
    private func file(_ options: [String:CJ] = [:], parent: String = "id:docs") throws -> ResolvedLocationItem {
        let fields: [String:CJ] = ["title":.string("Report.txt"),"type":.string("file"),"id":.string("id:report"),
            "version":.string(stamp),"downloadable":.bool(true),"size":.int(64),"path":.string("id:docs/id:report")]
        return try .init(row:.object(fields.merging(options) { _,new in new }),provider:.dropbox,folder:parent,
                         allowed:[.browse,.read,.preview,.details,.versions,.create,.move,.rename])
    }

    @Test func oldClientsStillDecodeExistingProviders() throws {
        let call = FileLocationRequest(workspace:UUID(),area:UUID())
        var object = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(call)) as? [String:Any])
        for marker: Int? in [nil, 1, HostCapability.ecosystemVersion, 999] {
            object["ecosystemVersion"] = marker
            let bytes = try JSONSerialization.data(withJSONObject:object)
            let request = try JSONDecoder().decode(FileLocationRequest.self,from:bytes)
            #expect(request.supports(.dropbox) == (marker == HostCapability.ecosystemVersion))
            #expect(request.supports(.onedrive))
            #expect(request.supports(.host))
        }
    }

    @Test func revisionHistoryPreservesFullPageAndMarksOverflow() throws {
        let item = try file()
        for count in [50, 100, 101] {
            let rows: [CJ] = (0..<count).map { .object(["version":.string("v" + String($0)), "type":.string("version")]) }
            let result = try FileLocationProjection.detail(.object(["items":.array(rows)]),provider:.dropbox,
                                                           item:item,action:.versions,ticket:"ticket")
            #expect(result.items.count == min(count,100))
            #expect(result.status == (count > 100 ? FileLocationStatus.partial : .available))
        }
    }

    @Test func listingBindsPathAndOpaqueRevision() throws {
        let item = try file()
        #expect(item.actions == [.read,.preview,.details,.versions,.move,.rename])
        #expect(try file(["downloadable":.bool(false)]).actions.isDisjoint(with:[.read,.preview]))
        #expect(try !file(["size":.int(FileCopyPlan.maximumBytes + 1)]).actions.contains(.read))
        for invalid: [String:CJ] in [
            ["version":.string("raw revision")], ["path":.string("id:other/id:report")],
            ["id":.string("report"),"path":.string("id:docs/report")], ["type":.string("package")],
            ["id":.string("id:docs"),"path":.string("id:docs/id:docs")], ["remoteItem":.bool(true)],
            ["shortcut":.string("outside")], ["name":.string("Other file")]
        ] {
            #expect(throws:ComponentAdapterError.invalid) { try file(invalid) }
        }
        let details = CJ.object(["id":.string(item.object),"version":.string("stale")])
        #expect(throws:ComponentAdapterError.conflict) {
            try FileLocationProjection.detail(details,provider:.dropbox,item:item,action:.details,ticket:"ticket")
        }
    }

    @Test func ticketsDoNotCrossConnectionsOrDevices() throws {
        let device = UUID()
        let ref = FileLocationReference(workspace:UUID(),area:UUID(),page:UUID(),binding:UUID(),revision:"A")
        let other = FileLocationReference(workspace:ref.workspace,area:ref.area,page:ref.page,binding:ref.binding,revision:"B")
        var tickets = FileLocationTickets()
        let issued = try tickets.issue([file()],reference:ref,device:device)
        let ticket = try #require(issued.first?.id)
        #expect(ticket != "id:report")
        #expect(try tickets.resolve(ticket,reference:ref,device:device).object == "id:report")
        #expect(throws:ComponentAdapterError.denied) { try tickets.resolve(ticket,reference:other,device:device) }
        #expect(throws:ComponentAdapterError.denied) { try tickets.resolve(ticket,reference:ref,device:UUID()) }
        tickets.revoke([ref.binding])
        #expect(throws:ComponentAdapterError.denied) { try tickets.resolve(ticket,reference:ref,device:device) }
    }
}

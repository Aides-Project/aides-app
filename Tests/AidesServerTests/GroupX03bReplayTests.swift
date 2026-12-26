import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor CalReplay: CalDAVTransport {
    enum Scenario { case normal, empty, revoked, concurrent, conflict, lost, weak, corrupt, denied }
    static let path = ["remote.php","dav","calendars","u","personal"]
    let scenario: Scenario
    private(set) var writes = 0
    private(set) var reads = 0
    private(set) var tag = "\"first\""
    private(set) var name = "event.ics"
    private(set) var content = GroupX03bDatesTests.series
    private var revoked = false
    init(_ scenario: Scenario) {
        self.scenario = scenario
        if scenario == .weak { tag = "W/\"first\"" }
    }

    func service(_ binding: String = "A") -> CalDAVService {
        CalDAVService(dav:self,path:Self.path,binding:binding,scopes:["cal.read","cal.move","cal.cancel","cal.create"],
                      check:{ try await self.check() })
    }
    func check() throws {
        if revoked { throw ComponentAdapterError.denied }
    }
    func calendarAddresses(path: [String]) async throws -> Set<String> { [] }
    private func response(_ properties: String, collection: Bool = false) throws -> [DAVRow] {
        let href = "/cloud/remote.php/dav/calendars/u/personal/" + (collection ? "" : name)
        let xml = """
        <multistatus xmlns="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <response><href>\(href)</href><propstat><prop>\(properties)</prop>
        <status>HTTP/1.1 200 OK</status></propstat></response></multistatus>
        """
        return try DAVPage.parse(response:.init(status:207,headers:[:],body:Data(xml.utf8)),
            endpoint:ServiceEndpoint(official:"https://origin.test/cloud"),path:Self.path,depth:1).rows
    }
    func find(path: [String], depth: Int, collection: Bool) async throws -> [DAVRow] {
        guard path == Self.path + (collection ? [] : [name]), depth == 0 else { throw ComponentAdapterError.denied }
        let access = scenario == .denied ? "<read/>" : "<all/>"
        let acl = "<current-user-privilege-set><privilege>\(access)</privilege></current-user-privilege-set>"
        if collection { return try response(acl + "<resourcetype><collection/><c:calendar/></resourcetype>",collection:true) }
        if scenario == .concurrent { tag = "\"other\"" }
        if scenario == .revoked { revoked = true }
        return try response(acl + "<getetag>\(tag)</getetag>")
    }
    func report(path: [String], _ query: DAVRead) async throws -> [DAVRow] {
        try check()
        guard path == Self.path else { throw ComponentAdapterError.denied }
        switch query {
        case .calendar(let start,let end):
            guard start < end, start.hasSuffix("Z") && end.hasSuffix("Z") else { throw ComponentAdapterError.invalid }
            if scenario == .empty { return [] }
            return try response("<getetag>\(tag)</getetag>")
        case .multiget(let names):
            guard names == [name] else { throw ComponentAdapterError.invalid }
            reads += 1
            return try response("<getetag>\(tag)</getetag><c:calendar-data><![CDATA[\(content)]]></c:calendar-data>")
        default: throw ComponentAdapterError.invalid
        }
    }
    func put(path: [String], data: Data, etag: String?) async throws -> ServiceResponse {
        try check()
        guard path.dropLast().elementsEqual(Self.path), let leaf = path.last,
              let text = String(data:data,encoding:.utf8) else { throw ComponentAdapterError.invalid }
        if let etag {
            guard leaf == name, tag == etag, DAVRow.strong(etag) else { throw ComponentAdapterError.conflict }
        } else {
            guard leaf == (try CalDocument(text)).uid + ".ics", leaf != name else { throw ComponentAdapterError.conflict }
        }
        writes += 1
        if scenario == .conflict { return .init(status:412,headers:[:],body:Data()) }
        content = scenario == .corrupt ? text.replacingOccurrences(of:"Review",with:"Injected") : text
        name = leaf
        tag = "\"second\""
        if scenario == .lost { throw ComponentAdapterError.unknown }
        return .init(status:etag == nil ? 201 : 204,headers:[:],body:Data())
    }
}

struct GroupX03bReplayTests {
    let query: CJ = .object(["resource":.string("personal"),"start":.string("2027-03-13"),
                              "end":.string("2027-03-20"),"offset":.int(0)])
    private func proposal(_ service: CalDAVService) async throws -> CJ {
        let result = try await service.list(query,caller:"view")
        let row = try #require(result["items"]?.list.first)
        var values = [String:CJ]()
        for key in ["id","version","resource","title","guests","notify"] { values[key] = row[key] }
        values["previousStart"] = row["start"]
        values["previousEnd"] = row["end"]
        values["start"] = .string("2027-03-14T11:15:00-07:00")
        values["end"] = .string("2027-03-14T12:15:00-07:00")
        values["scope"] = .string("single")
        return .object(values)
    }

    @Test func bindingActionsRequireBothSelectedOperationsAndAccountGrants() throws {
        let all: Set<String> = ["cal.read","cal.move","cal.cancel","cal.reply","cal.create","cal.agent","cal.sync"]
        #expect(GroupX03b.bindingScopes(account:all,operations:["events"]) == ["cal.read"])
        #expect(GroupX03b.bindingScopes(account:all,operations:[]).isEmpty)
        #expect(GroupX03b.bindingScopes(account:all,operations:["cal.move"]).isEmpty)
        for action in ["move","cancel","reply","create"] {
            let scope = "cal." + action
            let selected = ["events",action]
            #expect(GroupX03b.bindingScopes(account:all,operations:selected) == ["cal.read",scope])
            #expect(GroupX03b.bindingScopes(account:all.subtracting([scope]),operations:selected) == ["cal.read"])
            #expect(GroupX03b.bindingScopes(account:[scope],operations:selected).isEmpty)
        }
        #expect(GroupX03b.bindingScopes(account:all,operations:["agenda","refresh"]) == ["cal.read","cal.agent","cal.sync"])
    }

    @Test func limitedBindingSuppressesActionsAndRejectsWritesBeforeLookup() async throws {
        let site = CalReplay(.normal)
        let all: Set<String> = ["cal.read","cal.move","cal.cancel","cal.reply","cal.create"]
        for selected in [[],["move"],["cancel"]] {
            let scopes = GroupX03b.bindingScopes(account:all,operations:["events"] + selected)
            let service = CalDAVService(dav:site,path:CalReplay.path,binding:"limited",scopes:scopes,
                                        check:{ try await site.check() })
            let result = try await service.list(query,caller:"view")
            let item = try #require(result["items"]?.list.first)
            #expect(item["canMove"] == .bool(selected.contains("move")))
            #expect(item["canCancel"] == .bool(selected.contains("cancel")))
            #expect(item["canReply"] == .bool(false))
            let before = await site.reads
            for action in ["move","cancel","reply","create"] where !selected.contains(action) {
                await #expect(throws:ComponentAdapterError.denied) {
                    try await service.write(action,input:.object([:]),request:UUID())
                }
            }
            #expect(await site.reads == before)
            #expect(await site.writes == 0)
        }
    }

    @Test func reviewWriteAndReadback() async throws {
        let site = CalReplay(.normal)
        let service = await site.service()
        let draft = try await proposal(service)
        let result = try await service.write("move",input:draft,request:UUID())
        #expect(result["status"] == .string("verified"))
        #expect(await site.writes == 1)
        let otherDevice = await site.service("new")
        let page = try await otherDevice.list(query,caller:"view")
        #expect(page["items"]?.list.first?["start"] == .string("2027-03-14T11:15:00-07:00"))
        await #expect(throws:ComponentAdapterError.conflict) { try await service.write("move",input:draft,request:UUID()) }
        #expect(await site.writes == 1)
    }

    @Test func changeOrRevocationCannotBeReplayed() async throws {
        for mode in [CalReplay.Scenario.concurrent,.revoked,.weak,.denied,.normal] {
            let site = CalReplay(mode)
            let service = await site.service()
            let draft = try await proposal(service)
            let writer = mode == .normal ? await site.service("another-generation") : service
            await #expect(throws:ComponentAdapterError.self) { try await writer.write("move",input:draft,request:UUID()) }
            #expect(await site.writes == 0)
        }
    }

    @Test func serverConflictLostReceiptOrCorruptReadbackNeverResubmits() async throws {
        for mode in [CalReplay.Scenario.conflict,.lost,.corrupt] {
            let site = CalReplay(mode)
            let service = await site.service()
            let draft = try await proposal(service)
            await #expect(throws:mode == .conflict ? ComponentAdapterError.conflict : .unknown) {
                try await service.write("move",input:draft,request:UUID())
            }
            #expect(await site.writes == 1)
            #expect(await site.reads == (mode == .lost ? 2 : 3))
        }
    }

    @Test func createsOneStableUIDAndReturnsNoIdentifier() async throws {
        let site = CalReplay(.normal)
        let service = await site.service()
        let input: CJ = .object(["title":.string("Day"),"start":.string("2027-03-15"),"end":.string("2027-03-16")])
        let id = UUID()
        let receipt = try await service.write("create",input:input,request:id)
        #expect(receipt == .object(["status":.string("verified"),"resource":.string("personal")]))
        #expect(await site.name == id.uuidString.lowercased() + ".ics")
        await #expect(throws:ComponentAdapterError.conflict) { try await service.write("create",input:input,request:id) }
        #expect(await site.writes == 1)
    }

    @Test func emptyAgendaAndLocalOnlyProjection() async throws {
        let empty = await CalReplay(.empty).service()
        #expect(try await empty.list(query,caller:"agent") == .object(["items":.array([]),"next":.int(-1)]))
        let service = await CalReplay(.normal).service()
        let result = try await service.list(query,caller:"agent")
        let row = try #require(result["items"]?.list.first?.objectValue)
        #expect(Set(row.keys) == ["source","title","start","end","zone","allDay"])
        for route in GroupX03b.routes {
            #expect(route.scopes.contains("cal.read"))
            #expect(route.profile == "caldav")
            #expect(!route.uses.contains(.cloudModel))
            #expect(route.callers.contains("agent") == (route.operation == "agenda"))
            if route.action != "read" && route.action != "refresh" { #expect(route.callers == ["view"]) }
        }
    }
}

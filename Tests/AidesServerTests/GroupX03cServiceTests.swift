import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Replay 207 XML and conditional writes under a subpath without a real account.
private actor ContactReplay: CardStore {
    enum Mode { case success, forbidden, weak, race, changed, lost, removed, truncated, revoked, throttled, empty }
    var mode: Mode = .success
    var requests: [String] = []
    var resource = "a.vcf"
    var card = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:synthetic\r\nFN:Alex\r\nN:;;;;\r\nORG:Studio\r\nTEL;TYPE=work:+12025550100\r\nEMAIL:alex@example.invalid\r\nEND:VCARD\r\n"
    var tag = "\"r1\""
    func simulate(_ new:Mode) { mode = new }
    func access() throws -> CardAccess {
        requests.append("PROPFIND")
        if mode == .revoked { throw ComponentAdapterError.denied }
        return CardAccess(create:mode != .forbidden,update:mode != .forbidden)
    }

    func matches(_ text:String) throws -> [CardMatch] {
        let endpoint = try ServiceEndpoint(official:"https://example.test/cloud")
        let path = try DAVScope(profile:"carddav",uid:"fixture").home + ["book"]
        let plan = try DAVRead.contacts(text:text).plan(on:endpoint,path:path,action:"read",headers:[:],profile:"carddav")
        requests.append(plan.method)
        if mode == .throttled { throw ComponentAdapterError.unavailable }
        if mode == .empty { return [] }
        let rows = [resource,"b.vcf"].map { leaf in
            """
            <d:response><d:href>/cloud/remote.php/dav/addressbooks/users/fixture/book/\(leaf)</d:href>
            <d:propstat><d:prop><d:getetag>\(mode == .weak ? "W/" : "")\(tag)</d:getetag>
            <a:address-data>\(card)</a:address-data>
            </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }.joined()
        let xml = "<d:multistatus xmlns:d=\"DAV:\" xmlns:a=\"urn:ietf:params:xml:ns:carddav\">" + rows + "</d:multistatus>"
        let result = ServiceResponse(status:207,headers:[:],body:Data(xml.utf8))
        return try DAVPage.parse(response:result,endpoint:endpoint,path:path,depth:1).rows.map(CardMatch.init)
    }

    func get(_ name:String) -> ServiceResponse {
        requests.append("GET")
        if mode == .removed || resource != name { return ServiceResponse(status:404,headers:[:],body:Data()) }
        let etag = mode == .changed ? "\"r3\"" : (mode == .weak ? "W/" : "") + tag
        let body = mode == .truncated && tag == "\"r2\"" ? "" : card
        return ServiceResponse(status:200,headers:["etag":etag],body:Data(body.utf8))
    }

    func put(_ name:String,data:Data,etag:String?) throws -> ServiceResponse {
        let scope = try DAVScope(profile:"carddav",uid:"fixture")
        let path = scope.home + ["book",name]
        let action = etag == nil ? "create" : "update"
        let headers = try scope.conditions(path,action:action,etag:etag)
        let plan = try ServiceCommand.put(data).prepare(on:ServiceEndpoint(official:"https://example.test/cloud"),
            path:path,action:action,headers:headers,profile:"carddav")
        requests.append(plan.method)
        if let etag {
            #expect(plan.headers["if-match"] == etag)
            #expect(resource == name && etag == tag)
        } else {
            #expect(plan.headers["if-none-match"] == "*")
            #expect(name != resource)
        }
        if mode == .race { return ServiceResponse(status:412,headers:[:],body:Data()) }
        card = String(decoding:data,as:UTF8.self)
        resource = name
        tag = "\"r2\""
        if mode == .lost { throw ComponentAdapterError.unknown }
        return ServiceResponse(status:etag == nil ? 201 : 204,headers:["etag":tag],body:Data())
    }
}

struct GroupX03cServiceTests {
    private let store = ContactReplay()
    private let refs = CardReferences(scope:["installation","generation","book"])
    private var all: Set<String> { Set(GroupX03c.routes.flatMap(\.scopes)) }
    private var service: CardOperations { CardOperations(book:store,refs:refs,scopes:all) }
    private let query = CJ.object(["query":.string("Alex"),"offset":.int(0)])

    private func selection() async throws -> CJ {
        let rows = try await service.run("search",query)["items"]?.arrayValue
        return try #require(rows?.first?["id"])
    }

    private func change(_ id:CJ) -> CJ {
        .object(["id":id,"selectedName":.string("Alex"),"field":.string("phone"),"index":.int(1),
                 "previous":.string("+12025550100"),"value":.string("+12025550101")])
    }

    @Test func nativeSelectionAndMinimumModelProjection() async throws {
        let empty = try await service.run("search",.object(["query":.string(""),"offset":.int(0)]))
        #expect(empty["items"] == .array([]))
        #expect(await store.requests.isEmpty)
        let names = try await service.run("lookup",query)
        let item = CJ.object(["name":.string("Alex"),"organization":.string("Studio")])
        #expect(names["items"] == .array([item,item]))
        let result = try await service.run("search",query)
        let rows = try #require(result["items"]?.arrayValue)
        #expect(rows.count == 2 && rows[0]["id"] != rows[1]["id"])
        let token = try #require(rows.first?["id"])
        let emails = try await service.run("emails",.object(["id":token]))
        #expect(emails["items"]?.arrayValue?.first?["value"] == .string("alex@example.invalid"))
        let phones = try await service.run("phones",.object(["id":token]))
        #expect(phones["items"]?.arrayValue?.first?["label"] == .string("work"))
        await store.simulate(.empty)
        let absent = try await service.run("search",query)
        #expect(absent["items"] == .array([]))
    }

    @Test func generationsBooksAndFieldsDoNotShareAuthority() async throws {
        let id = try await selection()
        for changed in [["other","generation","book"],["installation","generation","other"],["installation","new","book"]] {
            let other = CardOperations(book:store,refs:CardReferences(scope:changed),scopes:all)
            await #expect(throws:ComponentAdapterError.denied) { try await other.run("emails",.object(["id":id])) }
        }
        let old = try refs.issue("card",name:"x.vcf",checksum:"abc",now:.now.addingTimeInterval(-601))
        #expect(throws:ComponentAdapterError.denied) { try refs.resolve("card",token:old) }
        let limited = CardOperations(book:store,refs:refs,scopes:["card.read","card.update"])
        await #expect(throws:ComponentAdapterError.denied) { try await limited.run("update",change(id)) }
        await #expect(throws:ComponentAdapterError.denied) { try await limited.run("lookup",query) }
        await #expect(throws:ComponentAdapterError.denied) { try await limited.run("phones",.object(["id":id])) }
        #expect(await store.requests == ["PROPFIND","REPORT"])
        await store.simulate(.revoked)
        await #expect(throws:ComponentAdapterError.denied) { try await service.run("emails",.object(["id":id])) }
        await store.simulate(.throttled)
        await #expect(throws:ComponentAdapterError.unavailable) { try await service.run("search",query) }
        await store.simulate(.success)
        _ = try await selection()
    }

    @Test func reviewLocksDraftAndDuplicateSet() async throws {
        let draft: [String:CJ] = ["name":.string("Alex"),"organization":.string("East"),"phone":.string(""),"email":.string("")]
        let result = try await service.run("duplicates",.object(draft))
        #expect(result["hasDuplicates"] == .bool(true))
        let token = try #require(result["review"])
        let approved = draft.merging(["review":token,"separate":.bool(true)]) { _,value in value }
        for altered in [["name":CJ.string("Other")],["separate":.bool(false)]] {
            let changed = approved.merging(altered) { _,value in value }
            await #expect(throws:ComponentAdapterError.conflict) { try await service.run("create",.object(changed)) }
        }
        await store.simulate(.empty)
        await #expect(throws:ComponentAdapterError.conflict) { try await service.run("create",.object(approved)) }
        await store.simulate(.success)
        let saved = try await service.run("create",.object(approved))
        #expect(saved == .object(["verified":.bool(true)]))
        await #expect(throws:ComponentAdapterError.conflict) { try await service.run("create",.object(approved)) }
        #expect(await store.requests.filter { $0 == "PUT" }.count == 1)
    }

    @Test func conditionalUpdateAndStaleHandle() async throws {
        let edit = try await change(selection())
        let result = try await service.run("update",edit)
        #expect(result == .object(["verified":.bool(true)]))
        #expect(await store.card.contains("TEL;TYPE=work:+12025550101"))
        #expect(await store.requests == ["PROPFIND","REPORT","PROPFIND","GET","PUT","GET"])
        await #expect(throws:ComponentAdapterError.conflict) { try await service.run("update",edit) }
    }

    @Test func readOnlyAndStaleBeforeWrite() async throws {
        for mode in [ContactReplay.Mode.forbidden,.weak,.changed,.removed] {
            await store.simulate(mode)
            let edit = try await change(selection())
            let expected = (mode == .forbidden || mode == .weak) ? ComponentAdapterError.denied : .conflict
            await #expect(throws:expected) { try await service.run("update",edit) }
        }
        #expect(await !store.requests.contains("PUT"))
    }

    @Test func conflictRefreshDoesNotRetry() async throws {
        let edit = try await change(selection())
        await store.simulate(.race)
        await #expect(throws:ComponentAdapterError.conflict) { try await service.run("update",edit) }
        #expect(await store.requests.suffix(2) == ["PUT","GET"])
        #expect(await store.requests.filter { $0 == "PUT" }.count == 1)
    }

    @Test func missingOrDamagedReceiptDoesNotRetry() async throws {
        for mode in [ContactReplay.Mode.lost,.truncated] {
            let isolated = GroupX03cServiceTests()
            let edit = try await isolated.change(isolated.selection())
            await isolated.store.simulate(mode)
            await #expect(throws:ComponentAdapterError.unknown) { try await isolated.service.run("update",edit) }
            #expect(await isolated.store.requests.filter { $0 == "PUT" }.count == 1)
            #expect(await isolated.store.card.contains("+12025550101"))
        }
    }
}

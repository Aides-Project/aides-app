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
    func changeSummary(name:String,organization:String) {
        card = card.replacingOccurrences(of:"FN:Alex",with:"FN:" + name)
            .replacingOccurrences(of:"ORG:Studio",with:"ORG:" + organization)
    }
    func labelPhone(_ label:String) {
        card = card.replacingOccurrences(of:"TEL;TYPE=work:",with:"item1.X-ABLabel:" + label + "\r\nitem1.TEL:")
    }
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

    @Test func lookupRejectsPrivateQueriesAndProviderFields() async throws {
        for value in ["Alex +1 (202) 555-0100","alex@example.invalid","https://example.invalid"] {
            let input = CJ.object(["query":.string(value),"offset":.int(0)])
            await #expect(throws:ComponentAdapterError.denied) { try await service.run("lookup",input) }
            for isName in [true,false] {
                let isolated = GroupX03cServiceTests()
                await isolated.store.changeSummary(name:isName ? value : "Alex",organization:isName ? "Alex" : value)
                await #expect(throws:ComponentAdapterError.denied) { try await isolated.service.run("lookup",query) }
            }
        }
        #expect(await store.requests.isEmpty)
    }

    @Test func nativeSummariesGateEachFieldAndRecheckRevocation() async throws {
        let draft:[String:CJ] = ["name":.string("Alex"),"organization":.string("East"),"phone":.string(""),"email":.string("")]
        for (scope,value) in [("card.email","help@example.invalid"),("card.phone","+1 (202) 555-0100")] {
            for isName in [true,false] {
                let replay = ContactReplay()
                await replay.changeSummary(name:isName ? value : "Alex",organization:isName ? "Alex" : value)
                let allowed = CardOperations(book:replay,refs:refs,scopes:["card.read","card.agent",scope])
                let limited = CardOperations(book:replay,refs:refs,scopes:["card.read","card.agent"])
                let revoked = CardOperations(book:replay,refs:refs,scopes:all.subtracting([scope]))
                for view in [limited,revoked] {
                    await #expect(throws:ComponentAdapterError.denied) { try await view.run("search",query) }
                    await #expect(throws:ComponentAdapterError.denied) { try await view.run("duplicates",.object(draft)) }
                }
                await #expect(throws:ComponentAdapterError.denied) { try await allowed.run("lookup",query) }
                let result = try await allowed.run("search",query)
                let review = try await allowed.run("duplicates",.object(draft))
                for page in [result,review] {
                    #expect(page["items"]?.arrayValue?.first?[isName ? "name" : "organization"] == .string(value))
                }
                let id = try #require(result["items"]?.arrayValue?.first?["id"])
                let other = scope == "card.phone" ? "emails" : "phones"
                await #expect(throws:ComponentAdapterError.denied) { try await revoked.run(other,.object(["id":id])) }
                let token = try #require(review["review"])
                let approved = draft.merging(["review":token,"separate":.bool(true)]) { _,value in value }
                await #expect(throws:ComponentAdapterError.denied) { try await revoked.run("create",.object(approved)) }
                #expect(await replay.requests.contains("PUT") == false)
            }
        }
    }

    @Test func phoneLabelsCannotExposeAnUnauthorizedMailbox() async throws {
        await store.labelPhone("help@example.invalid")
        let id = try await selection()
        let limited = CardOperations(book:store,refs:refs,scopes:all.subtracting(["card.email"]))
        await #expect(throws:ComponentAdapterError.denied) { try await limited.run("phones",.object(["id":id])) }
        let result = try await service.run("phones",.object(["id":id]))
        #expect(result["items"]?.arrayValue?.first?["label"] == .string("help@example.invalid"))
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
        for altered in [["organization":CJ.string("Other")],["separate":.bool(false)]] {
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


    @Test func scopeAndProjectionStaySeparateFromOtherDAVSources() throws {
        let source = try #require(ComponentServiceSource.source("carddav"))
        let definitions: [CJ] = GroupX03c.routes.map { route in
            .object(["id":.string(route.operation),"connection":.string("carddav"),
                     "availability":.array(route.callers.sorted().map(CJ.string)),
                     "execution":.object(["adapter":.string("host"),"profile":.object(["id":.string("carddav")]),
                                          "action":.string(route.action),
                                          "capability":.string(route.action == "refresh" ? "sync" : "service")])])
        }
        let connector = CJ.object(["connections":.array([.object(["id":.string("carddav"),"origin":.string(GroupX03c.origin)])]),
                                   "operations":.array(definitions)])
        let grant = try ServiceSourceGrant(source:source,component:"contacts",definition:connector,catalog:GroupX03c.routes)
        #expect(grant.scopes == ["card.read","card.create","card.update","card.phone","card.email","card.sync","card.agent"])
        #expect(throws:ComponentAdapterError.denied) {
            try ServiceSourceGrant(source:source,component:"calendar",definition:connector,catalog:GroupX03c.routes)
        }
        #expect(GroupX03c.routes.filter { $0.callers.contains("agent") }.map(\.operation) == ["lookup"])
        #expect(GroupX03c.routes.filter { $0.callers.contains("widget") }.map(\.operation) == ["status"])
        #expect(!GroupX03c.routes.contains { $0.uses.contains(.cloudModel) })
    }

    @Test func unrelatedResultsAndBadOffsetsDoNotProject() async throws {
        for query in [CJ.object(["query":.string("Other"),"offset":.int(0)]),
                      CJ.object(["query":.string("Alex"),"offset":.int(7)])] {
            await #expect(throws:ComponentAdapterError.invalid) { try await service.run("lookup",query) }
        }
    }

    @Test func objectRequiresItsOwnWriteACLAndCurrentTag() throws {
        let path = try DAVScope(profile:"carddav",uid:"fixture").home + ["book","a.vcf"]
        for write in [true,false] {
            let xml = """
            <multistatus xmlns="DAV:"><response>
            <href>/cloud/remote.php/dav/addressbooks/users/fixture/book/a.vcf</href>
            <propstat><prop><getetag>"a"</getetag><resourcetype/>
            <current-user-privilege-set><privilege><read/></privilege>
            \(write ? "<privilege><write-content/></privilege>" : "")
            </current-user-privilege-set></prop><status>HTTP/1.1 200</status></propstat></response></multistatus>
            """
            let response = ServiceResponse(status:207,headers:[:],body:Data(xml.utf8))
            let page = try DAVPage.parse(response:response,endpoint:ServiceEndpoint(official:"https://example.test/cloud"),
                                         path:path,depth:0,collection:false)
            let row = try #require(page.rows.first)
            if write {
                try CardBook.checkObject(row,etag:"\"a\"")
                #expect(throws:ComponentAdapterError.conflict) { try CardBook.checkObject(row,etag:"\"older\"") }
            } else {
                #expect(throws:ComponentAdapterError.denied) { try CardBook.checkObject(row,etag:"\"a\"") }
            }
        }
    }
}

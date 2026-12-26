import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor BloggerSandbox {
    typealias F = BloggerFixture
    enum Failure { case none, lost, missing, denied, stale, offline, wrongTime, wrongState, wrongID }
    private(set) var writes = 0
    private(set) var post = F.post
    private var failure = Failure.none
    private var role = "ADMIN"
    private var afterWrite = false

    func configure(_ failure: Failure) { self.failure = failure; afterWrite = false }
    func demote() { role = "AUTHOR" }
    func change() { post["content"] = .string("<p>New text</p>") }

    nonisolated func api(_ op: String, _ input: [String:CJ], binding: String = "local") throws -> BloggerAPI {
        try BloggerAPI(intent:GroupS08IntentTests.intent(op,input,binding:binding)) { command,path,query,headers in
            try await self.send(command,path,query,headers)
        }
    }

    func send(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem],
              _ headers: [String:String]) throws -> ServiceResponse {
        let endpoint = try ServiceEndpoint(official:BloggerIntent.origin)
        let posts = ["blogger","v3","blogs","14","posts"]
        let item = posts + ["89"]
        if case .get = command {
            if failure == .offline { throw ServiceTransportError.connection }
            if failure == .denied { return try F.response(.object([:]),status:403) }
            if path == BloggerAPI.blogs { return try F.response(F.blogs) }
            if path == BloggerAPI.blogs + ["14"] { return try F.response(F.pair(role)) }
            guard path == item else { throw ComponentAdapterError.denied }
            if failure == .missing && afterWrite { return try F.response(.object([:]),status:404) }
            return try F.response(.object(post))
        }
        let plan = try command.prepare(on:endpoint,path:path,action:path == posts ? "create" : "update",
                                       headers:headers,profile:"blogger")
        #expect(plan.mutating)
        if failure == .stale { return try F.response(.object([:]),status:412) }
        if path != posts { #expect(headers["If-Match"] == "\"abc\"") }
        switch command {
        case .post(let draft), .patch(let draft):
            if plan.method == "POST" {
                #expect(path == posts && query == [.init(name:"isDraft",value:"true")])
            } else {
                #expect(plan.method == "PATCH" && path == item && query == [.init(name:"publish",value:"false")])
            }
            #expect(draft["status"] == nil && draft["author"] == nil && draft["blog"] == nil)
            #expect(draft["content"]?.text.contains("<script>") == false)
            post.merge(draft.objectValue ?? [:]) { _,new in new }
            post["status"] = .string("DRAFT")
        case .bloggerPublish:
            #expect(plan.method == "POST" && plan.body?.isEmpty == true && path == item + ["publish"])
            post["status"] = .string(query.isEmpty || failure == .wrongState ? "LIVE" : "SCHEDULED")
            if !query.isEmpty {
                #expect(query == [.init(name:"publishDate",value:"2035-10-27T14:00:00Z")])
                post["published"] = .string(failure == .wrongTime ? "2035-10-27T15:00:00Z" : "2035-10-27T14:00:00Z")
            } else { post["url"] = .string("https://site.example/2026/12/news.html") }
        default: throw ComponentAdapterError.denied
        }
        afterWrite = true
        writes += 1
        if failure == .lost { throw ComponentAdapterError.unknown }
        var receipt = post
        if failure == .wrongID { receipt["id"] = .string("12") }
        return try F.response(.object(receipt))
    }
}

struct GroupS08WriteTests {
    typealias I = GroupS08IntentTests

    private func prepare(_ server: BloggerSandbox, gate: BloggerGate, op: String,
                         body: String? = nil) async throws -> [String:CJ] {
        var fields = I.draft
        if op != "create" { fields["id"] = .string("89") }
        if let body { fields["body"] = .string(body) }
        let result = try await server.api("compare",fields).compare(gate)
        #expect(result["preview"]?.text.contains("Brief") == true)
        #expect(result["status"] == .string("ok"))
        for field in ["version","domain","author"] { fields[field] = .string(try result.field(field)) }
        if ["publish","schedule"].contains(op) { fields.merge(I.publish) { _,value in value } }
        if op == "schedule" { fields["when"] = .string("2035-10-27T10:00:00-04:00") }
        return fields
    }

    @Test func createEditCancelAndPublish() async throws {
        let server = BloggerSandbox(), gate = BloggerGate()
        let first = try await prepare(server,gate:gate,op:"create")
        let created = try await gate.write(server.api("create",first))
        #expect(created["items"]?.list.first?["state"] == .string("DRAFT"))
        let edit = try await prepare(server,gate:gate,op:"edit",body:"Corrected")
        let edited = try await gate.write(server.api("edit",edit))
        #expect(edited["items"]?.list.first?["body"] == .string("Corrected"))
        let cancelled = try await prepare(server,gate:gate,op:"publish",body:"Corrected")
        let intent = try server.api("publish",cancelled).intent
        let draft = try BloggerDraft(intent.input)
        let details = try draft.review(intent,account:"Editor",now:.now)
        #expect(details.contains("Anyone") && details.contains("America/New_York") && details.contains("Corrected"))
        // Cancelling in the gateway does not invoke the adapter.
        #expect(await server.writes == 2)
        let publish = try await prepare(server,gate:gate,op:"publish",body:"Corrected")
        let receipt = try await gate.write(server.api("publish",publish))
        let item = receipt["items"]?.list.first
        #expect(item?["state"] == .string("LIVE") && item?["link"] == .string("https://site.example/2026/12/news.html"))
        #expect(await server.writes == 3)
        await #expect(throws:ComponentAdapterError.conflict) { try await gate.write(server.api("publish",cancelled)) }
    }

    @Test func scheduleUsesReadback() async throws {
        for failure in [BloggerSandbox.Failure.none,.wrongState,.wrongTime,.wrongID,.missing] {
            let server = BloggerSandbox(), gate = BloggerGate()
            let input = try await prepare(server,gate:gate,op:"schedule")
            await server.configure(failure)
            if failure == .none {
                let result = try await gate.write(server.api("schedule",input))
                #expect(result["items"]?.list.first?["state"] == .string("SCHEDULED"))
                #expect(result["items"]?.list.first?["link"] == nil)
            } else {
                await #expect(throws:ComponentAdapterError.unknown) { try await gate.write(server.api("schedule",input)) }
            }
            #expect(await server.writes == 1)
        }
    }

    @Test func lostCreateReceiptAndConcurrentAttempts() async throws {
        let server = BloggerSandbox(), gate = BloggerGate()
        let first = try await prepare(server,gate:gate,op:"create")
        let second = try await prepare(server,gate:gate,op:"create")
        await server.configure(.lost)
        let errors = await withTaskGroup(of: ComponentAdapterError?.self) { group in
            for input in [first,second] {
                group.addTask {
                    do { _ = try await gate.write(server.api("create",input)); return nil }
                    catch { return error as? ComponentAdapterError }
                }
            }
            var result = [ComponentAdapterError]()
            for await failure in group { if let failure { result.append(failure) } }
            return result
        }
        #expect(errors.contains(.unknown) && errors.contains(.conflict))
        await #expect(throws:ComponentAdapterError.conflict) { try await gate.write(server.api("create",second)) }
        #expect(await server.post["status"] == .string("DRAFT"))
        #expect(await server.writes == 1)
    }

    @Test func changesAfterPreviewAndRoleDowngradeBlockDispatch() async throws {
        for mode in ["demoted","edited","different","changed","generation","stale","revoked"] {
            let server = BloggerSandbox(), gate = BloggerGate()
            var fields = try await prepare(server,gate:gate,op:"publish",body:mode == "different" ? "Not saved" : nil)
            switch mode {
            case "demoted": await server.demote()
            case "edited": await server.change()
            case "changed": fields["title"] = .string("Another")
            case "stale": await server.configure(.stale)
            case "revoked": await server.configure(.denied)
            default: break
            }
            let api = try server.api("publish",fields,binding:mode == "generation" ? "other" : "local")
            await #expect(throws: mode == "revoked" ? ComponentAdapterError.denied : .conflict) { try await gate.write(api) }
            #expect(await server.writes == 0)
        }
    }

    @Test func expiryRestartDisconnectAndBackoff() async throws {
        let gate = BloggerGate(), now = ContinuousClock.now, id = UUID()
        let ticket = try await gate.preview(selection:"a",snapshot:"b",now:now)
        await #expect(throws:ComponentAdapterError.conflict) {
            try await gate.verify(ticket,selection:"a",now:now + .seconds(300))
        }
        await #expect(throws:ComponentAdapterError.conflict) { try await BloggerGate().verify(ticket,selection:"a") }
        await gate.delay(id,retry:12,now:now)
        await #expect(throws:ComponentAdapterError.unavailable) { try await gate.check(id,now:now + .seconds(11)) }
        try await gate.check(id,now:now + .seconds(12))
        let server = BloggerSandbox()
        let api = try server.api("blogs",[:])
        await server.configure(.offline)
        await #expect(throws:ServiceTransportError.connection) { try await api.read() }
        await server.configure(.none)
        #expect(try await api.read()["items"]?.list.count == 2)
    }
}

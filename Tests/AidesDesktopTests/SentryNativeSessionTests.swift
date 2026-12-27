import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SentryNativeSessionTests {
    typealias J = ComponentJSON
    @MainActor final class Host {
        let area = UUID(), account = UUID().uuidString, workspace = UUID().uuidString
        var connected = true, revokeOnApprove = false
        var allowed = ["issues","detail","trend"]
        var scopes = ["event.read"]
        var fixtures = SentryNativeTests()
        var commands = [J]()
        var links = [String]()
        var reply: J?
        var rows: [J] {
            (77...86).map { id in
                fixtures.row.updating("id",.string(String(id))).updating("link",.string("https://sentry.io/organizations/12/issues/\(id)/"))
            }
        }
        var binding: J {
            .object(["id":.string("view"),"kind":.string("view"),"entry":.string("sentry"),
                "enabled":.bool(true),"version":.number(1),"installation":.string("app"),
                "configuration":.object(["resource":.string(fixtures.resource)]),
                "area":.string(area.uuidString),"connector":.string("grant"),"connectorVersion":.number(2)])
        }

        var spec: J?
        var catalog: J {
            let names = SentryNativeAccess.fields.keys.sorted()
            let ops: [J] = names.map { name in
                .object(["id":.string(name),"connection":.string("sentry"),"resources":.array([.string("project")]),
                    "availability":.array([.string("view")]),"execution":.object(["adapter":.string("host"),
                        "version":.number(1),"capability":.string("service"),"action":.string("read"),
                        "profile":.object(["id":.string("sentry")])])])
            }
            let purpose = Dictionary(uniqueKeysWithValues:names.map { ($0,J.array([.string("display")])) })
            let connector = (spec ?? .object(["operations":.array(ops)])).updating("purposeUses",.object(purpose))
            let installation = J.object(["id":.string("app"),"manifest":.object(["id":.string("sentry")]),
                "generation":.string("g1"),"connectors":.object(["sentry":connector])])
            let grant = J.object(["id":.string("grant"),"kind":.string("connector"),"entry":.string("sentry"),
                "version":.number(2),"area":.string(area.uuidString),"installation":.string("app"),
                "enabled":.bool(true),"connection":.string(account),"operations":.array(allowed.map(J.string)),
                "resources":.array([.string(fixtures.resource)])])
            let identity = J.object(["id":.string(account),"entry":.string("sentry"),"method":.string("token"),
                "name":.string("Sentry QA"),"declaration":.string("sentry"),
                "origin":.string("https://sentry.io"),"installation":.string("app"),
                "scopes":.array(scopes.map(J.string)),"serviceOperations":.array(names.map(J.string))])
            return .object(["workspaceID":.string(workspace),"revision":.number(1),"bindings":.array([binding,grant]),
                "installations":.array([installation]),"connections":.array([identity]),
                "accountAccess":.object([account:.object(["status":.string("active")])])])
        }

        func page(language: String) throws -> ComponentPage {
            if let folder = ProcessInfo.processInfo.environment["AIDES_SENTRY_COMPONENT"] {
                func load(_ name: String) throws -> J {
                    let file = URL(fileURLWithPath:folder).appending(path:name + ".json")
                    return try JSONDecoder().decode(J.self,from:Data(contentsOf:file))
                }
                spec = try UnpackedComponentFixture(at: URL(filePath: folder)).connector("sentry")
                return try ComponentPage(load("views/sentry"),tables:["en":load("locales/en"),"zh-Hans":load("locales/zh-Hans")],
                                         preferences:[language])
            }
            let names = SentryNativeAccess.fields.keys.sorted()
            let actions = names.map { name in
                let input = Dictionary(uniqueKeysWithValues:(SentryNativeAccess.fields[name] ?? []).map { ($0,J.string("$state."+$0)) })
                return J.object(["id":.string(name),"operation":.string(name),"input":.object(input)])
            }
            let layout = names.map { name in
                J.object(["type":.string("result"),"action":.string(name),"itemsKey":.string("items"),
                          "fields":.array(["link","github","vercel"].map(J.string))])
            }
            var keys = ["component.name","component.description"]
            keys += "previous_week next_week today start_date new_event move_event event_title all_day_date cancel create_event filter no_results no_visible_entries copy bool.true bool.false".split(separator:" ").map { "ui." + $0 }
            let labels = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string($0)) })
            return try ComponentPage(.object(["presentationVersion":.number(4),"title":.string("Sentry"),
                "state":.object(["resource":.string(""),"id":.string(""),"days":.string("7"),"version":.string(""),"page":.string("1")]),
                "actions":.array(actions),"layout":.array(layout)]),tables:["en":.object(labels)])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            if fields["action"] == .string("catalog") { return self.catalog }
            let command = J.object(fields)
            if command.text("action") == "invoke" {
                self.commands.append(command)
                return .object(["status":.string("waiting"),"approval":fields["requestID"] ?? .null,
                                "summary":.string("Review"),"pickup":.bool(true)])
            }
            guard command.text("action") == "approve", let request = self.commands.last,
                  command["approval"] == request["requestID"] else { throw ServerError.invalidResponse }
            if command["allow"] == .bool(false) { return .object(["status":.string("denied")]) }
            if self.revokeOnApprove { self.connected = false }
            let output = self.reply ?? self.fixtures.list.updating("items",.array(self.rows)).updating("next",.string("2"))
            return .object(["status":.string("ok"),"data":output])
        }

        func start(language: String = "en") async throws -> SentryNativeSession {
            let page = try page(language:language)
            await client.refresh(force:true)
            return try #require(SentryNativeSession(client:client,binding:binding,page:page,connected:{ self.connected },
                linksFor:{ action,_,_ in self.links.append(action.fieldID); return nil }))
        }
    }

    func settle(_ session: SentryNativeSession) async throws {
        let until = ContinuousClock.now.advanced(by:.seconds(2))
        while session.busy && ContinuousClock.now < until { await Task.yield() }
        try #require(!session.busy)
    }

    func approve(_ session: SentryNativeSession, paired: Bool = false, allow: Bool = true) async throws {
        try await settle(session)
        let request = try #require(session.pending)
        if paired { await session.pickup(request,interval:.zero) }
        else { session.decide(request,allow:allow) }
        session.decide(request,allow:true)
        try await settle(session)
    }

    @Test func onlyVisibleRowsAndBoundedPages() async throws {
        let host = Host()
        let session = try await host.start()
        #expect(session.access.allowed == ["issues","detail","trend"])
        session.read("detail",issue:"77")
        session.turn(2)
        #expect(host.commands.isEmpty && session.query.days == 7)
        session.edit(days:7,version:"app@1.2.3")
        session.read("issues")
        try await approve(session,paired:true)
        #expect(host.links == ["issues"])
        #expect(session.result?.rows.count == 10)
        session.turn(3)
        session.read("detail",issue:"90")
        host.reply = host.fixtures.list
        session.turn(2)
        try await approve(session)
        #expect(host.commands.count == 2)
        #expect(host.commands.last?["input"]?.text("page") == "2")
        #expect(host.commands.last?["readOnly"] == .bool(false))
        session.turn(3)
        session.read("detail",issue:"78")
        session.read("detail",issue:"77")
        try await approve(session,allow:false)
        #expect(host.commands.count == 3 && session.notice == "denied")
        #expect(host.commands.last?["input"]?.text("version") == "app@1.2.3")
        #expect(host.commands.last?["input"]?["page"] == nil)
        #expect(session.result == nil)
        session.edit(days:30,version:"")
        #expect(session.query.page == 1 && session.query.days == 30)
    }

    @Test func revokedWhileReplyInFlightAndScopeLoss() async throws {
        let host = Host()
        host.allowed = ["issues"]
        let session = try await host.start(language:"zh-Hans")
        session.read("trend")
        #expect(host.commands.isEmpty)
        host.revokeOnApprove = true
        session.read("issues")
        try await approve(session)
        #expect(!session.current && session.result == nil && host.links.isEmpty)
        host.connected = true
        #expect(!session.current)
        host.scopes = []
        await host.client.refresh(force:true)
        #expect(SentryNativeAccess(host.client,binding:host.binding) == nil)
    }

    @Test func invalidAndExpiredRepliesCannotOpenOriginals() async throws {
        let host = Host()
        let session = try await host.start()
        host.reply = host.fixtures.list.updating("raw",.string("private"))
        session.read("issues")
        try await approve(session)
        #expect(host.links.isEmpty && session.result == nil && session.notice == "failed")
        host.reply = nil
        session.read("issues")
        try await approve(session)
        session.expire(now:.distantFuture)
        session.read("detail",issue:"77")
        #expect(session.result == nil && host.commands.count == 2 && session.notice == "expired")
    }

    @Test func partialDetailsPreserveOnlyVerifiedData() async throws {
        let host = Host()
        let session = try await host.start()
        session.read("issues")
        try await approve(session)
        let row = host.fixtures.row.updating("association",.string("none")).updating("frames",.array([]))
        host.reply = host.fixtures.list.updating("items",.array([row]))
            .updating("frames",.array([])).updating("status",.string("partial"))
        session.read("detail",issue:"77")
        try await approve(session)
        let result = try #require(session.result)
        #expect(result.status == "partial" && result.operation == "detail")
        #expect(result.rows[0]["eventDate"] == nil && result.rows[0]["firstRelease"] == nil)
        #expect(result.rows[0]["link"] == nil && host.links == ["issues","detail"])
        session.edit(days:14,version:"app@1.2.3")
        #expect(session.result == nil && session.notice.isEmpty)
    }

    @Test func serverBackoffAndTrendIsolation() async throws {
        let host = Host()
        let session = try await host.start()
        session.edit(days:7,version:"app@1.2.3")
        host.reply = host.fixtures.list.updating("status",.string("rateLimited"))
            .updating("retryAfter",.number(25)).updating("items",.array([]))
        session.read("trend")
        try await approve(session)
        #expect(session.notice == "rateLimited" && session.retry != nil)
        session.read("issues")
        #expect(host.commands.count == 1 && host.commands.first?["input"]?["version"] == nil)
        session.expire(now:.distantFuture)
        #expect(session.retry == nil)
    }
}

import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupWidgetLeaseTests {
    typealias JSON = ComponentJSON

    @MainActor
    private final class Host {
        let area = UUID()
        let workspace = UUID()
        var device = UUID()
        var online = true, active = true, visible = true
        var connection = 1
        var revision = 1
        var account = "first"
        var generation = "package-one"
        var allowed = true
        var display = true
        var resourceAllowed = true
        var status = "active"
        var profile = "miro"
        var anonymous = false
        var hidden = false
        var size = "small"
        var expires: Int?
        var accessExpires: Int?
        var sourceVersion = 1
        var reply: JSON = .object(["count":.number(3)])
        var actions = [String]()
        var duringRead: (@MainActor () async -> Void)?
        var duringPage: (() -> Void)?

        lazy var widget: JSON = .object([
            "id":.string("tile"),"area":.string(area.uuidString),"enabled":.bool(true),"version":.number(1),
            "entry":.string("count"),"kind":.string("widget"),"installation":.string("service"),
            "connector":.string("connector"),"connectorVersion":.number(1),
            "configuration":.object(["resource":.string("team")])
        ])
        var page: JSON = .object([
            "title":.string("Count"),"layout":.array([.object(["type":.string("text"),"text":.string("Count")])]),
            "dataSources":.array([.object(["id":.string("rows"),"operation":.string("count"),
                "input":.object(["resource":.string("$state.resource")])])])
        ])
        var definition: JSON?
        var tables: JSON?

        var catalog: JSON {
            let names = JSON.array([.string("count")])
            let purposes = JSON.array([.string("display")])
            let execution = JSON.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string("service"),"action":.string("read"),"profile":.object(["id":.string(profile)])])
            let op = JSON.object(["id":.string("count"),"execution":execution,"availability":.array([.string("widget")]),
                "effects":.array([.string("read"),.string("outbound")])]).updating("connection",anonymous ? nil : .string(profile))
            let source = JSON.object(["id":.string("connector"),"kind":.string("connector"),"entry":.string(profile),
                "area":.string(area.uuidString),"installation":.string("service"),"version":.number(Double(sourceVersion)),
                "enabled":.bool(true),"operations":names,"resources":.array([.string("team")]),
                "resourcePurposes":.object(["team":resourceAllowed ? purposes : .array([])])])
                .updating("connection",anonymous ? nil : .string(account)).updating("expires",expires.map{ .number(Double($0)) })
            let row = JSON.object(["id":.string(account),"entry":.string(profile),"installation":.string("service"),
                                   "name":.string("Same name"),"serviceOperations":allowed ? names : .array([])])
            let permissions = JSON.object(["status":.string(status)]).updating("expiresAt",accessExpires.map{ .number(Double($0)) })
            let connector = (definition ?? .object(["operations":.array([op])]))
                .updating("purposeUses",.object(["count":display ? purposes : .array([])]))
            let package = JSON.object(["id":.string("service"),"generation":.string(generation),
                       "connectors":.object([profile:connector])]).updating("locales",tables)
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden),"size":.string(size)]))
            return .object(["revision":.number(Double(revision)),"workspaceID":.string(workspace.uuidString),
                "installations":.array([package]),"bindings":.array([source,card]),"connections":.array([row]),
                "accountAccess":.object([account:permissions])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in
            try await self.handle(fields)
        }

        func handle(_ fields: ComponentClient.Payload) async throws -> JSON {
            let action = fields["action"]?.stringValue ?? ""
            if action == "catalog" { return self.catalog }
            self.actions.append(action)
            guard fields["binding"] == self.widget["id"] else { throw ServerError.invalidResponse }
            if action == "page" {
                self.duringPage?()
                return .object(["page":self.page])
            }
            guard action == "invoke", fields["readOnly"] == .bool(true), fields["operation"] == .string("count"),
                  fields["source"] == .string("rows") || fields["source"] == .string("count"),
                  fields["input"]?["resource"] == .string("team") else { throw ServerError.invalidResponse }
            let captured = self.reply
            if let run = self.duringRead { self.duringRead = nil; await run() }
            return .object(["status":.string("ok"),"data":captured])
        }

        func grant() -> ServiceWidgetLease? {
            ServiceWidgetLease(client,binding:widget,online:online,active:active,visible:visible,
                               device:device,connection:connection)
        }

        func load(_ session: ServiceWidgetSession) async {
            await client.refresh(force:true)
            await session.load(client,binding:widget,scope:grant)
        }
    }

    @Test(arguments:["offline","background","hidden","scrolled","account","reconnect","device","epoch",
                     "package","paused","operation","purpose","resource","version","resize"])
    func rechecksBetweenRequestAndRender(_ change: String) async {
        let host = Host(), session = ServiceWidgetSession()
        host.duringRead = { [unowned host] in
            switch change {
            case "offline": host.online = false
            case "background": host.active = false
            case "hidden": host.hidden = true
            case "scrolled": host.visible = false
            case "account": host.account = "second"
            case "reconnect": host.connection += 1
            case "device": host.device = UUID()
            case "epoch": host.revision += 1
            case "package": host.generation = "package-two"
            case "paused": host.status = "paused"
            case "operation": host.allowed = false
            case "purpose": host.display = false
            case "resource": host.resourceAllowed = false
            case "version": host.sourceVersion += 1
            default: host.size = "large"
            }
            await host.client.refresh(force:true)
        }
        await host.load(session)
        #expect(host.actions == ["page","invoke"])
        #expect((session.snapshot?.data["rows"] == host.reply) == (change == "resize"))
        #expect(session.current(host.grant()) == (change == "resize"))
    }

    @Test func oldNonCooperativeReplyCannotReplaceNewRead() async {
        let host = Host(), session = ServiceWidgetSession()
        host.duringRead = { [unowned host] in
            session.clear()
            host.reply = .object(["count":.number(7)])
            await host.load(session)
        }
        await host.load(session)
        #expect(host.actions == ["page","invoke","page","invoke"])
        #expect(session.snapshot?.data["rows"] == host.reply)
        host.reply = .object(["status":.string("denied"),"count":.number(2)])
        await host.load(session)
        #expect(session.snapshot == nil)
        #expect(session.failure != nil)
    }

    @Test func noInvocationWhenScopeOrPurposeLost() async {
        let host = Host(), session = ServiceWidgetSession()
        host.duringPage = { [unowned host] in host.active = false }
        await host.load(session)
        #expect(host.actions == ["page"])
        host.duringPage = nil
        await host.load(session)
        #expect(host.actions == ["page"])
        host.active = true
        host.display = false
        await host.load(session)
        #expect(host.actions == ["page","page"])
        #expect(session.snapshot == nil && session.failure != nil)
    }

    @Test func accountAndResourceRestrictionsPreventProviderReads() async {
        let host = Host(), session = ServiceWidgetSession()
        host.resourceAllowed = false
        await host.load(session)
        #expect(session.snapshot == nil)
        host.resourceAllowed = true
        host.allowed = false
        await host.load(session)
        #expect(session.snapshot == nil)
        host.allowed = true
        host.page = host.page.updating("actions",.array([.object(["id":.string("write"),"operation":.string("count")])]))
        await host.load(session)
        #expect(session.snapshot == nil)
        #expect(host.actions == ["page","page","page"])
    }

    @Test func noDataRevivalAfterExpiryWhileWaiting() async {
        let host = Host(), session = ServiceWidgetSession()
        host.duringRead = {
            if let deadline = session.deadline { session.expire(at:deadline) }
        }
        await host.load(session)
        #expect(session.snapshot == nil && !session.current(host.grant()))
        #expect(session.failure != nil && !session.busy)
    }

    @Test func earliestDeadlineAndUnrelatedLegacySources() async throws {
        let host = Host(), session = ServiceWidgetSession()
        let now = Date.now
        let first = Int(now.timeIntervalSince1970) + 100
        host.expires = first + 20
        host.accessExpires = first
        host.widget = host.widget.updating("expires",.number(Double(first + 10)))
        await host.load(session)
        let deadline = try #require(session.deadline)
        #expect(deadline == Date(timeIntervalSince1970:Double(first)))
        #expect(!session.current(host.grant(),now:deadline))
        session.expire(at:deadline)
        #expect(session.snapshot == nil && !session.busy)
        host.profile = "openalex"
        host.anonymous = true
        await host.client.refresh(force:true)
        #expect(!host.client.usesServiceWidget(host.widget))
        host.profile = "webdav"
        host.anonymous = false
        await host.client.refresh(force:true)
        #expect(!host.client.usesServiceWidget(host.widget))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MIRO_WIDGET"] != nil))
    func nativePackage() async throws {
        let host = Host(), session = ServiceWidgetSession()
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_MIRO_WIDGET"])
        func json(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self,from:Data(contentsOf:URL(filePath:root).appending(path:path+".json")))
        }
        host.tables = try .object(["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")])
        host.page = try json("widgets/miro")
        host.definition = try json("connector/miro")
        host.reply = .object(["resource":.string("team"),"status":.string("ok"),"items":.array([]),
                              "asOf":.string("2026-12-26T16:00:00Z"),"count":.number(3),"frame":.string("canvas")])
        host.widget = host.widget.updating("entry",.string("miro"))
            .updating("configuration",.object(["resource":.string("team"),"frame":.string("canvas")]))
        for language in ["en","zh-Hans"] {
            host.client.componentPreferences = [language]
            await host.load(session)
            #expect(session.snapshot?.data["count"] == host.reply)
            #expect(session.snapshot?.page.title.hasPrefix("@") == false)
            session.clear()
            #expect(session.snapshot == nil)
        }
        #expect(host.actions == ["page","invoke","page","invoke"])
    }
}

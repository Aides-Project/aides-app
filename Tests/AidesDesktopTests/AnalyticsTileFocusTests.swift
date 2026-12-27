import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AnalyticsTileFocusTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let device = UUID(), workspace = UUID(), area = UUID()
        var account = UUID().uuidString
        let source: String
        let resource: String
        var online = true, active = true, visible = true, hidden = false
        var connection = 1, days = 7
        var target = "connector", operation = "report", changed: (() async -> Void)?
        var deny: String?
        var actions = [String]()
        var package, definition, card, locales: J?
        let focus = AnalyticsTileFocus()
        let session = ServiceWidgetSession()

        init(_ source: String) {
            self.source = source
            self.resource = source == "ga4" ? "123/456" : "https://example.org/News/"
        }

        var fields: J { .object(["resource": .string(resource), "days": .number(Double(days))]) }
        var widget: J { binding("widget").updating("configuration", fields) }
        var view: J { binding("view").updating("connector", .string(target)) }
        func binding(_ kind: String) -> J {
            let binding = J.object(["id": .string(kind), "kind": .string(kind), "entry": .string(source),
                "installation": .string("one"), "enabled": .bool(true), "area": .string(area.uuidString),
                "version": .number(1), "connector": .string("connector"), "connectorVersion": .number(2)])
            return deny == kind ? binding.updating("expires", .number(1)) : binding
        }

        var catalog: J {
            let profile = J.string(source)
            let slot = J.string(source == "ga4" ? "property" : "site")
            let origin = J.string(source == "ga4" ? "https://analyticsdata.googleapis.com" : "https://www.googleapis.com")
            let report = J.array([.string("report")])
            let display = J.array([.string("display")])
            let op = J.object(["id": .string("report"), "connection": profile, "resources": .array([slot]),
                "effects": .array([.string("read"), .string("outbound")]),
                "execution": .object(["adapter": .string("host"), "version": .number(1), "capability": .string("service"),
                                      "action": .string("read"), "profile": .object(["id": profile])]),
                "availability": .array([.string("view"), .string("widget")])])
            let base = J.object(["operations": .array([op]),
                "resources": .array([.object(["id": slot, "type": .string("resource")])]),
                "connections": .array([.object(["id": profile, "origin": origin])])])
            let connector = (definition ?? base).updating("purposeUses", .object(["report": display]))
            let entry = J.object(["id": profile, "requires": .array([.string("connector:" + source)])])
            let manifest = J.object(["id": .string("website-analytics"), "views": .array([entry]), "widgets": .array([entry])])
            let item = J.object(["id": .string("one"), "manifest": package ?? manifest, "generation": .string("g"),
                                 "connectors": .object([source: connector])]).updating("locales", locales ?? .object(["en": .object(["tile.name": .string("Trend")])]))
            let grant = binding("connector").updating("version", .number(2)).updating("connection", .string(account))
                .updating("operations", deny == "operation" ? .array([]) : report)
                .updating("resources", .array([.string(deny == "resource" ? resource.lowercased() : resource)]))
                .updating("resourcePurposes", .object([resource: deny == "display" ? .array([]) : display]))
            let row = J.object(["id": .string(account), "name": .string("Same name"), "entry": profile,
                "installation": .string("one"), "declaration": deny == "profile" ? .string("ga4agent") : profile,
                "method": .string("oauth"), "origin": origin, "serviceOperations": deny == "scope" ? .array([]) : report])
            let access = J.object(["status": .string("active")]).updating("expiresAt", deny == "account" ? .number(1) : nil)
            let layout = widget.updating("widgetLayout", .object(["hidden": .bool(hidden)]))
            return .object(["revision": .number(1), "workspaceID": .string(workspace.uuidString), "installations": .array([item]),
                "bindings": .array([grant, layout, view]), "connections": .array([row]), "accountAccess": .object([account: access])])
        }

        var layout: J {
            let read = J.object(["id": .string("report"), "operation": .string(operation),
                "input": .object(["resource": .string("$state.resource"), "days": .string("$state.days")])])
            return .object(["presentationVersion": .number(4), "title": .string("Trend"), "target": .string(source),
                "dataSources": .array([read]), "layout": .array([.object(["type": .string("text"), "text": .string("Trend")])])])
        }

        lazy var client = ComponentClient(area: area) { [unowned self] fields in
            try await self.handle(fields)
        }
        func handle(_ request: ComponentClient.Payload) async throws -> J {
            if request["action"] == .string("catalog") { return catalog }
            actions.append(request["action"]?.stringValue ?? "")
            guard request["binding"] == widget["id"] else { throw ServerError.invalidResponse }
            if request["action"] == .string("page") { return .object(["page": card ?? layout]) }
            guard request["action"] == .string("invoke"), request["readOnly"] == .bool(true),
                  request["operation"] == .string("report"), request["source"] == .string("report"),
                  request["input"] == fields else { throw ServerError.invalidResponse }
            if let changed { await changed() }
            if deny == "server" { return .object(["status": .string("denied")]) }
            let data = AnalyticsTileReportTests.sample(source, resource: resource)
            return .object(["status": .string("ok"), "data": data])
        }

        var grant: AnalyticsTileAccess? {
            AnalyticsTileAccess(client, widget: widget, device: device, connection: connection,
                                online: online, active: active, visible: visible)
        }
        func read() async {
            await client.refresh(force: true)
            guard let grant else { return }
            await session.load(client, binding: widget, validate: grant.validate, scope: { self.grant?.lease })
        }
        func stage() -> Bool {
            guard let grant else { return false }
            return focus.stage(widget, session: session, access: grant, client: client)
        }
        func take(now: Date = .now) -> J? {
            focus.take(view: view, client: client, device: device, connection: connection, online: online, now: now)
        }
    }

    @Test func expireDisplayedReportAndClearPendingNavigation() async throws {
        let host = Host("ga4")
        await host.read()
        let deadline = try #require(host.session.deadline)
        let grant = try #require(host.grant)
        try #require(host.stage())
        #expect(grant.report(in: host.session) != nil)
        host.session.expire(at: deadline)
        #expect(host.session.snapshot == nil && grant.report(in: host.session) == nil)
        #expect(host.take(now: deadline) == nil && !host.stage())
        #expect(host.actions == ["page", "invoke"])
    }

    @Test(arguments: ["ga4", "searchconsole"])
    func explicitReadAndSingleUseFilters(_ source: String) async throws {
        let host = Host(source)
        await host.client.refresh(force: true)
        #expect(AnalyticsTileFocus.applies(host.widget, client: host.client))
        #expect(!AnalyticsTileFocus.applies(host.view, client: host.client) && !host.stage() && host.actions.isEmpty)
        await host.read()
        try #require(host.stage())
        let fields = try #require(host.take())
        #expect(fields.text("resource") == host.resource && fields.text("days") == "7")
        #expect(fields.text("endDate") == "2026-03-11" && fields.text("page") == "1" && fields.text("listPage") == "1")
        #expect(fields.objectValue?.count == 6)
        #expect(source == "ga4" ? fields["traffic"] == .string("organic") : fields["keyword"] == .string(""))
        #expect(host.take() == nil && host.actions == ["page", "invoke"])
        host.deny = "server"
        await host.read()
        #expect(host.session.snapshot == nil && !host.stage() && host.session.failure != nil)
    }

    @Test(arguments: ["device", "target", "view", "account", "display", "hidden", "reconnect", "offline",
                      "selection", "expiry", "days", "sameName"])
    func changedTargetOrAccessClearsPending(_ change: String) async throws {
        let host = Host("searchconsole")
        await host.read()
        try #require(host.stage())
        switch change {
        case "device":
            #expect(host.focus.take(view: host.view, client: host.client, device: UUID(), connection: 1, online: true) == nil)
        case "target": host.target = "different"
        case "hidden": host.hidden = true
        case "reconnect": host.connection += 1
        case "offline": host.online = false
        case "selection": host.focus.keepOnly(nil)
        case "days": host.days = 14
        case "sameName": host.account = UUID().uuidString
        default: host.deny = change
        }
        await host.client.refresh(force: true)
        #expect(host.take(now: change == "expiry" ? .distantFuture : .now) == nil)
        #expect(host.actions == ["page", "invoke"])
    }

    @Test(arguments: ["widget", "connector", "account", "scope", "display", "operation", "profile", "resource", "details"])
    func preventDisallowedReads(_ change: String) async {
        let host = Host("searchconsole")
        host.deny = change
        if change == "details" { host.operation = "details" }
        await host.read()
        #expect(host.actions == (change == "details" ? ["page"] : []))
        #expect(host.session.snapshot == nil)
    }

    @Test(arguments: ["expired", "withdrawn", "hidden", "otherAccount", "offline", "inactive", "scrolled"])
    func discardLateReads(_ change: String) async {
        let host = Host("ga4")
        host.changed = { [unowned host] in
            switch change {
            case "withdrawn": host.deny = "display"
            case "hidden": host.hidden = true
            case "otherAccount": host.account = UUID().uuidString
            case "offline": host.online = false
            case "inactive": host.active = false
            case "scrolled": host.visible = false
            default: if let deadline = host.session.deadline { host.session.expire(at: deadline) }
            }
            await host.client.refresh(force: true)
        }
        await host.read()
        #expect(host.actions == ["page", "invoke"] && host.session.snapshot == nil && !host.stage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_WIDGET"] != nil))
    func packageContract() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_ANALYTICS_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root))
        func json(_ path: String) throws -> J {
            try JSONDecoder().decode(J.self, from: Data(contentsOf: URL(filePath: root).appending(path: path + ".json")))
        }
        let locales = try ["en": json("locales/en"), "zh-Hans": json("locales/zh-Hans")]
        for language in ["en", "zh-Hans"] {
            for source in ["ga4", "searchconsole"] {
                let host = Host(source)
                host.package = unpacked.manifest
                host.definition = try unpacked.connector(source)
                host.card = try unpacked.liveWidget(source)
                host.locales = .object(locales)
                host.client.componentPreferences = [language]
                await host.read()
                let snapshot = try #require(host.session.snapshot)
                #expect(snapshot.page.title == locales[language]?.text("widget." + source + ".name"))
                try #require(host.stage())
                let fields = try #require(host.take())
                let page = try ComponentPage(json("views/" + source), tables: locales, preferences: [language])
                let state = try #require(page.content["state"])
                #expect(fields == state.updating("resource", .string(host.resource)).updating("endDate", .string("2026-03-11")))
                #expect(host.actions == ["page", "invoke"])
            }
        }
    }
}

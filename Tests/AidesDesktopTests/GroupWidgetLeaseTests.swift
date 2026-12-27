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
        var manifest: JSON?
        var botReceive = true
        var bot: Bool { manifest?.fieldID == "bot-channels" }
        var operation: String { bot ? "status" : profile == "blogger" ? "queue" : "count" }
        var resource: String { bot ? profile : profile == "blogger" ? "14" : "team" }
        var displayUntil: Int?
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
            let names = JSON.array([.string(operation)])
            let purposes = JSON.array([.string("display")])
            let execution = JSON.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string("service"),"action":.string("read"),"profile":.object(["id":.string(profile)])])
            let op = JSON.object(["id":.string(operation),"execution":execution,"availability":.array([.string("widget")]),
                "effects":.array([.string("read"),.string("outbound")])]).updating("connection",anonymous ? nil : .string(profile))
            let source = JSON.object(["id":.string("connector"),"kind":.string("connector"),"entry":.string(profile),
                "area":.string(area.uuidString),"installation":.string("service"),"version":.number(Double(sourceVersion)),
                "enabled":.bool(true),"operations":names,"resources":.array([.string(resource)]),
                "resourcePurposes":.object([resource:resourceAllowed ? purposes : .array([])])])
                .updating("connection",anonymous ? nil : .string(account)).updating("expires",expires.map{ .number(Double($0)) })
            var row = JSON.object(["id":.string(account),"entry":.string(profile),"installation":.string("service"),
                                   "name":.string("Same name"),"serviceOperations":allowed ? names : .array([])])
            if bot {
                row = row.updating("declaration",.string(profile)).updating("method",.string("token"))
                    .updating("scopes",botReceive ? .array([.string("bot.receive")]) : .array([]))
            }
            let permissions = JSON.object(["status":.string(status)]).updating("expiresAt",accessExpires.map{ .number(Double($0)) })
            let connector = (definition ?? .object(["operations":.array([op])]))
                .updating("purposeUses",.object([operation:display ? purposes : .array([])]))
            let package = JSON.object(["id":.string("service"),"generation":.string(generation),
                       "connectors":.object([profile:connector])]).updating("locales",tables).updating("manifest",manifest)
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
            guard action == "invoke", fields["readOnly"] == .bool(true), fields["operation"] == .string(operation),
                  fields["source"] == .string(operation) || (!bot && fields["source"] == .string("rows")),
                  fields["input"]?["resource"] == .string(resource) else { throw ServerError.invalidResponse }
            let captured = self.reply
            if let run = self.duringRead { self.duringRead = nil; await run() }
            return JSON.object(["status":.string("ok"),"data":captured])
                .updating("displayUntil",displayUntil.map { .number(Double($0)) })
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

    @Test func leaseReportsVerifiedReasonsWithoutStartingReads() async {
        let host = Host()
        func blocker(device: UUID? = UUID(), now: Date = .now) -> ServiceWidgetLease.Blocker? {
            do {
                _ = try ServiceWidgetLease(validating:host.client,binding:host.widget,online:host.online,
                    active:host.active,visible:host.visible,device:device,connection:host.connection,now:now)
                return nil
            } catch { return error }
        }
        #expect(blocker() == .verification)
        await host.client.refresh(force:true)
        #expect(blocker() == nil)
        #expect(blocker(device:nil) == .device)
        host.online = false
        #expect(blocker() == .offline)
        host.online = true
        // Exercise the inclusive expiry boundary while the catalog is still
        // present. A grant already expired at refresh invalidates it instead.
        let expiry = Int(Date.now.timeIntervalSince1970) + 3600
        host.expires = expiry
        await host.client.refresh(force:true)
        let deadline = Date(timeIntervalSince1970:Double(expiry))
        #expect(blocker(now:deadline.addingTimeInterval(-1)) == nil)
        #expect(blocker(now:deadline) == .expired)
        #expect(blocker(now:deadline.addingTimeInterval(1)) == .expired)
        host.expires = Int(Date.now.timeIntervalSince1970) - 5
        await host.client.refresh(force:true)
        #expect(host.client.catalog == nil)
        #expect(host.client.message == L10n.text("Access expired. Reload the page."))
        #expect(blocker() == .verification)
        host.expires = nil
        host.status = "paused"
        await host.client.refresh(force:true)
        #expect(blocker() == .account(.paused))
        host.status = "futureStatus"
        await host.client.refresh(force:true)
        #expect(blocker() == .verification)
        #expect(host.actions.isEmpty)
    }

    @Test func hostRestrictionsAndAccountPauseRemainIndependent() async throws {
        let host = Host()
        func check(legacy: Bool, enabled: Bool = true, restricted: Bool = false) async throws -> ServiceWidgetLease.Blocker? {
            let member = JSON.array([.string(host.area.uuidString)])
            let package = try #require(host.catalog.items("installations").first)
                .updating("memberAreas", member).updating("pausedComponentAreas", restricted ? member : .array([]))
            let snapshot = host.catalog.updating("memberships", .bool(true)).updating("areaEnabled", .bool(enabled))
                .updating("installations", .array([package]))
                .updating(legacy ? "componentPause" : "componentsAlwaysOn", .number(1))
            let client = ComponentClient(area: host.area) { fields in
                #expect(fields["action"] == .string("catalog"))
                return snapshot
            }
            await client.refresh()
            do {
                _ = try ServiceWidgetLease(validating: client, binding: host.widget, online: true,
                    active: true, visible: true, device: host.device, connection: host.connection)
                return nil
            } catch { return error }
        }
        #expect(try await check(legacy: true, enabled: false) == .legacyRestriction)
        #expect(try await check(legacy: true, restricted: true) == .legacyRestriction)
        #expect(try await check(legacy: false) == nil)
        host.status = "paused"
        #expect(try await check(legacy: false) == .account(.paused))
    }

    @Test func accountRefusalPurgesContentAndDoesNotBecomeEmpty() async {
        for state in [ExternalServiceState.expired, .paused, .disconnected, .signInRequired] {
            let host = Host(), session = ServiceWidgetSession()
            host.reply = .object(["status":.string(state.rawValue), "items":.array([])])
            await host.load(session)
            #expect(session.snapshot == nil)
            #expect(session.failure == state.message)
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
        #expect(host.client.serviceWidgetKind(host.widget) == nil)
        host.profile = "webdav"
        host.anonymous = false
        await host.client.refresh(force:true)
        #expect(host.client.serviceWidgetKind(host.widget) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MIRO_WIDGET"] != nil))
    func nativePackage() async throws {
        let host = Host(), session = ServiceWidgetSession()
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_MIRO_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root))
        func json(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self,from:Data(contentsOf:URL(filePath:root).appending(path:path+".json")))
        }
        host.tables = try .object(["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")])
        host.manifest = unpacked.manifest
        host.page = try unpacked.liveWidget("miro")
        host.definition = try unpacked.connector("miro")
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

extension GroupWidgetLeaseTests {
    @Test(arguments: ["discord","telegram"])
    func closedBotStatusUsesTheActiveServiceLease(_ profile: String) async throws {
        let host = Host(), session = ServiceWidgetSession()
        host.profile = profile
        host.widget = host.widget.updating("entry",.string(profile)).updating("configuration",nil)
        host.manifest = .object(["id":.string("bot-channels"),"widgets":.array([
            .object(["id":.string(profile),"requires":.array([.string("connector:" + profile)])])])])
        let source = JSON.object(["id":.string("status"),"operation":.string("status"),
                                  "input":.object(["resource":.string(profile)])])
        host.page = host.page.updating("presentationVersion",.number(4)).updating("target",.string(profile))
            .updating("dataSources",.array([source]))
        host.tables = .object(["en":.object(["ui.status.offline":.string("Offline")]),
                               "zh-Hans":.object(["ui.status.offline":.string("离线")])])
        host.client.componentPreferences = ["zh-Hans"]
        let raw = JSON.object(["status":.string("offline"),"updated":.number(0),"pending":.number(3),
                               "gap":.bool(true),"unknown":.number(0)])
        host.reply = raw
        await host.load(session)
        #expect(host.grant()?.kind == .botStatus)
        #expect(session.snapshot?.data["status"]?["updated"] == .null)
        #expect(session.snapshot?.data["status"]?["status"] == .string("离线"))
        #expect(host.actions == ["page","invoke"])

        host.botReceive = false
        await host.load(session)
        #expect(host.client.serviceWidgetKind(host.widget) == .botStatus)
        #expect(host.grant() == nil && session.snapshot == nil)
        #expect(host.actions == ["page","invoke"])

        host.botReceive = true
        host.reply = raw.updating("body",.string("unexpected"))
        await host.load(session)
        #expect(session.snapshot == nil && session.failure != nil)
        host.reply = raw
        host.duringRead = { [unowned host] in host.active = false }
        await host.load(session)
        #expect(session.snapshot == nil)
        host.active = true
        host.actions = []
        host.page = host.page.updating("dataSources",.array([source.updating("operation",.string("inbox"))]))
        await host.load(session)
        #expect(session.snapshot == nil && session.failure != nil)
        #expect(host.actions == ["page"])
    }

    @Test(arguments: ["polar","googlehealth","miro","asana","trello","jira"])
    func dedicatedPanelOrSharedRead(_ profile: String) async {
        let host = Host()
        let health = ["polar","googlehealth"].contains(profile)
        let project = !health && profile != "miro"
        host.profile = profile
        host.manifest = .object(["id":.string(health ? "health" : project ? "project-management" : "miro")])
        host.widget = host.widget.updating("entry",.string(profile))
        await host.client.refresh(force:true)
        #expect((host.client.healthTilePackage(host.widget) != nil) == health)
        #expect(ProjectWidgetFocus.applies(host.widget,client:host.client) == project)
        #expect(host.client.serviceWidgetKind(host.widget) == (health ? nil : .service))
        #expect(host.client.serviceWidgetKind(host.widget.updating("kind",.string("view"))) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_BLOGGER_WIDGET"] != nil))
    func bloggerPackageShowsCountsAndManualRefreshGuidanceInBothLanguages() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_BLOGGER_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root))
        func json(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: URL(filePath: root).appending(path: path + ".json")))
        }
        let host = Host(), session = ServiceWidgetSession()
        host.profile = "blogger"
        host.widget = host.widget.updating("entry", .string("blogger"))
            .updating("configuration", .object(["resource": .string("14")]))
        host.manifest = unpacked.manifest
        host.page = try unpacked.liveWidget("blogger")
        host.definition = try unpacked.connector("blogger")
        host.tables = try .object(["en": json("locales/en"), "zh-Hans": json("locales/zh-Hans")])
        host.reply = .object(["source": .string("blogger"), "resource": .string("14"),
            "status": .string("partial"), "drafts": .number(0), "scheduled": .number(200),
            "asOf": .string(Date.now.ISO8601Format())])
        for language in ["en", "zh-Hans"] {
            host.client.componentPreferences = [language]
            host.displayUntil = Int(Date.now.timeIntervalSince1970) + 60
            await host.load(session)
            let snapshot = try #require(session.snapshot)
            #expect(snapshot.data["queue"] == host.reply)
            #expect(snapshot.page.title == host.tables?[language]?["widget.blogger.name"]?.stringValue)
            session.expire(at: try #require(session.deadline))
            #expect(session.snapshot?.data.isEmpty == true)
            #expect(session.snapshot?.failures.first == host.tables?[language]?["tile.error"]?.stringValue)
            #expect(session.snapshot?.page.content["target"] == .string("blogger"))
        }
        #expect(host.actions == ["page", "invoke", "page", "invoke"])
    }

    @Test func bloggerQueueCannotRenewOnReloadAndExpiresToNavigationOnly() async throws {
        let host = Host(), session = ServiceWidgetSession()
        host.profile = "blogger"
        host.widget = host.widget.updating("entry",.string("blogger"))
            .updating("configuration",.object(["resource":.string("14")]))
        let source: JSON = .object(["id":.string("queue"), "operation":.string("queue"),
                                    "input":.object(["resource":.string("$state.resource")])])
        host.page = host.page.updating("dataSources",.array([source])).updating("target",.string("blogger"))
            .updating("errorState",.string("Open Blogger posts and check counts."))
        let time = Int(Date.now.timeIntervalSince1970) - 240
        let sample: JSON = .object(["source":.string("blogger"), "resource":.string("14"),
            "status":.string("partial"), "drafts":.number(200), "scheduled":.number(0),
            "asOf":.string(Date(timeIntervalSince1970:Double(time)).ISO8601Format())])
        host.reply = sample
        await host.load(session)
        #expect(session.snapshot?.data.isEmpty == true)
        host.displayUntil = time + 3600
        await host.load(session)
        #expect(session.snapshot?.data["queue"] == sample)
        #expect(session.deadline == Date(timeIntervalSince1970:Double(time + 300)))
        host.displayUntil = time + 270
        await host.load(session)
        let end = try #require(session.deadline)
        #expect(end == Date(timeIntervalSince1970:Double(time + 270)))
        session.expire(at:end)
        #expect(session.snapshot?.data.isEmpty == true)
        #expect(session.snapshot?.page.content["target"] == .string("blogger"))
        #expect(session.snapshot?.failures == ["Open Blogger posts and check counts."])
        for bad in [sample.updating("items",.array([])), sample.updating("resource",.string("15")),
                    sample.updating("asOf",.string(Date.distantPast.ISO8601Format()))] {
            host.reply = bad
            await host.load(session)
            #expect(session.snapshot?.data.isEmpty == true)
        }
        host.reply = sample
        host.duringRead = { [unowned host] in host.active = false }
        await host.load(session)
        #expect(session.snapshot == nil)
    }

    @Test func narrowerCardContractStopsBeforeServiceRead() async {
        let host = Host(), session = ServiceWidgetSession()
        await host.client.refresh(force:true)
        await session.load(host.client,binding:host.widget.updating("version",.number(2)),scope:host.grant)
        #expect(host.actions.isEmpty)
        await session.load(host.client,binding:host.widget,validate:{ _ in
            throw ComponentPage.Invalid.unsupported
        },scope:host.grant)
        #expect(host.actions == ["page"])
        #expect(session.snapshot == nil && session.failure != nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_BOT_WIDGET"] != nil))
    func botPackageProjectsAllFiveStatesBeforeRendering() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_BOT_WIDGET"])
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: root))
        func json(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self,from:Data(contentsOf:URL(filePath:root).appending(path:path+".json")))
        }
        for profile in ["discord","telegram"] {
            let host = Host(), session = ServiceWidgetSession()
            host.profile = profile
            host.widget = host.widget.updating("entry",.string(profile)).updating("configuration",nil)
            host.manifest = unpacked.manifest
            host.definition = try unpacked.connector(profile)
            host.page = try unpacked.liveWidget(profile)
            host.tables = try .object(["en":json("locales/en"),"zh-Hans":json("locales/zh-Hans")])
            for language in ["en","zh-Hans"] {
                host.client.componentPreferences = [language]
                for state in ["ready","connecting","offline","paused","conflict"] {
                    for time in [0.0,1_800_000_000.0] {
                        host.reply = .object(["status":.string(state),"pending":.number(2),"unknown":.number(1),
                                              "gap":.bool(false),"updated":.number(time)])
                        await host.load(session)
                        let data = try #require(session.snapshot?.data["status"])
                        #expect(data["status"] == host.tables?[language]?["ui.status." + state])
                        let stamp = Date(timeIntervalSince1970:time).ISO8601Format()
                        #expect(data["updated"] == (time == 0 ? .null : .string(stamp)))
                        #expect(data["pending"] == .number(2) && data["unknown"] == .number(1))
                    }
                }
            }
            #expect(host.actions == Array(repeating:["page","invoke"],count:20).flatMap { $0 })
        }
    }
}

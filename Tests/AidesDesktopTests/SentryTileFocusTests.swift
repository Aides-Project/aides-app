import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SentryTileFocusTests {
    typealias J = ComponentJSON

    @MainActor final class Host {
        let area = UUID(), workspace = UUID()
        var device = UUID(), account = UUID().uuidString, connection = 1
        var resource = SentryTileTrendTests.resource
        var allowed = true, hidden = false, active = true, online = true, visible = true
        var status = "active", profile = "sentry", target = "link", generation = "one"
        var viewResource: String?, expiry: J?, scopes = ["event.read"], operations = ["trend"]
        var component: J?, connector: J?, tile: J?
        var tables = ["en":J.object([:])]
        var calls = [String]()
        var response = SentryTileTrendTests.data()
        var duringRead: (() async -> Void)?
        let session = SentryTileSession()

        func binding(_ kind: String) -> J {
            .object(["id":.string(kind),"kind":.string(kind),"entry":.string("sentry"),
                     "area":.string(area.uuidString),"installation":.string("install"),
                     "enabled":.bool(true),"connector":.string("link"),"connectorVersion":.number(2),
                     "version":.number(1)])
        }
        var widget: J { binding("widget").updating("configuration",.object(["resource":.string(resource)])) }
        var view: J { binding("view").updating("connector",.string(target))
            .updating("configuration",.object(["resource":.string(viewResource ?? resource)])) }
        var catalog: J {
            let display = J.array([.string("display")])
            let names = J.array(operations.map(J.string))
            let execution = J.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                      "action":.string("read"),"profile":.object(["id":.string(profile)])])
            let trend = J.object(["id":.string("trend"),"connection":.string("sentry"),"execution":execution,
                "resources":.array([.string("project")]),"effects":.array([.string("read"),.string("outbound")]),
                "availability":.array([.string("view"),.string("widget")])])
            let definition = (connector ?? .object(["operations":.array([trend])]))
                .updating("purposeUses",.object(["trend":display]))
            let roots = Set([resource,viewResource ?? resource]).sorted()
            let purposes = J.object(Dictionary(uniqueKeysWithValues:roots.map { ($0,allowed ? display : .array([])) }))
            let link = binding("connector").updating("connector",nil).updating("connectorVersion",nil)
                .updating("id",.string("link")).updating("version",.number(2)).updating("operations",names)
                .updating("connection",.string(account)).updating("resources",.array(roots.map(J.string)))
                .updating("resourcePurposes",purposes)
            let row = J.object(["id":.string(account),"entry":.string("sentry"),"installation":.string("install"),
                                "method":.string("token"),"declaration":.string("sentry"),"origin":.string("https://sentry.io"),
                                "name":.string("Demo"),"scopes":.array(scopes.map(J.string)),"serviceOperations":names])
            let entry = J.object(["id":.string("sentry"),"requires":.array([.string("connector:sentry")])])
            let manifest = component ?? J.object(["id":.string("sentry"),"widgets":.array([entry]),"views":.array([entry])])
            let package = J.object(["id":.string("install"),"generation":.string(generation),"manifest":manifest,
                                    "connectors":.object(["sentry":definition]),"locales":.object(tables)])
            let card = widget.updating("widgetLayout",.object(["hidden":.bool(hidden)]))
            let access = J.object(["status":.string(status)]).updating("expiresAt",expiry)
            return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                "installations":.array([package]),"bindings":.array([link,card,view]),"connections":.array([row]),
                "accountAccess":.object([account:access])])
        }
        var layout: J {
            let resource = J.object(["type":.string("string"),"format":.string("resource"),
                                     "minLength":.number(5),"maxLength":.number(512)])
            let config = J.object(["type":.string("object"),"properties":.object(["resource":resource]),
                                   "required":.array([.string("resource")]),"additionalProperties":.bool(false)])
            let source = J.object(["id":.string("trend"),"operation":.string("trend"),
                "input":.object(["resource":.string("$state.resource"),"days":.string("7")])])
            let text = J.object(["type":.string("text"),"text":.string("Week")])
            return tile ?? .object(["title":.string("Sentry"),"target":.string("sentry"),
                                   "presentationVersion":.number(4),"configuration":config,
                                   "dataSources":.array([source]),"layout":.array([text])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] fields in try await self.handle(fields) }

        func handle(_ fields: ComponentClient.Payload) async throws -> J {
            let action = fields["action"]?.stringValue ?? ""
            if action == "catalog" { return catalog }
            calls.append(action)
            guard fields["binding"] == widget["id"] else { throw ServerError.invalidResponse }
            if action == "page" { return .object(["page":layout]) }
            guard action == "invoke", fields["readOnly"] == .bool(true), fields["source"] == .string("trend"),
                  fields["operation"] == .string("trend"), fields["requestID"]?.stringValue != nil,
                  fields["input"] == .object(["resource":.string(resource),"days":.string("7")])
            else { throw ServerError.invalidResponse }
            let previous = response
            await duringRead?()
            return .object(["status":.string("ok"),"data":previous])
        }

        var focus: SentryTileFocus? {
            SentryTileFocus(client,widget:widget,device:device,connection:connection,online:online,active:active,visible:visible)
        }

        func read() async {
            await client.refresh(force:true)
            await session.read(client,widget:widget,current:{ self.focus })
        }
    }

    @Test func exactDestinationRequiresNoAutomaticRead() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        #expect(SentryTileFocus.applies(host.widget,client:host.client))
        #expect(!SentryTileFocus.applies(host.view,client:host.client))
        let focus = try #require(host.focus)
        #expect(focus.canOpen(host.client,widget:host.widget))
        #expect(host.calls.isEmpty)
        await host.read()
        let trend = try #require(SentryTileTrend(host.response,resource:host.resource))
        #expect(host.session.result(for:host.focus) == .received(trend))
        let until = try #require(host.session.deadline)
        #expect(host.session.result(for:host.focus,now:until) == nil)
        host.viewResource = "12/34/demo/team/other"
        await host.client.refresh(force:true)
        #expect(host.focus?.canOpen(host.client,widget:host.widget) == false)
        host.viewResource = nil
        host.target = "other"
        await host.client.refresh(force:true)
        #expect(host.focus?.canOpen(host.client,widget:host.widget) == false)
        #expect(host.calls == ["page","invoke"])
    }

    @Test(arguments:["device","generation","account","mapping","connection","offline","hidden","inactive",
                     "away","purposes","paused","operation","profile","scope","expiry","dismiss"])
    func revokeDuringRequest(_ reason: String) async {
        let h = Host()
        h.duringRead = { [unowned h] in
            switch reason {
            case "device": h.device = UUID()
            case "generation": h.generation = "two"
            case "account": h.account = UUID().uuidString
            case "mapping": h.resource = "12/34/demo/team/other"
            case "connection": h.connection += 1
            case "offline": h.online = false
            case "hidden": h.hidden = true
            case "inactive": h.active = false
            case "away": h.visible = false
            case "purposes": h.allowed = false
            case "paused": h.status = "paused"
            case "operation": h.operations = ["issues"]
            case "profile": h.profile = "jira"
            case "scope": h.scopes.append("org.read")
            case "expiry": h.expiry = .number(1)
            default: h.session.clear()
            }
            await h.client.refresh(force:true)
        }
        await h.read()
        #expect(h.calls == ["page","invoke"])
        #expect(h.session.result(for:h.focus) == nil)
        #expect(h.session.deadline == nil)
    }

    @Test func noRequestWithoutAuthorityOrWithModifiedTemplate() async {
        let h = Host()
        h.allowed = false
        await h.read()
        h.allowed = true
        h.active = false
        await h.read()
        #expect(h.calls.isEmpty)
        h.active = true
        let base = h.layout
        for (key,value): (String,J) in [("target",.string("other")),("state",.object([:])),
                                        ("dataSources",.array([])),("configuration",.object([:]))] {
            h.tile = base.updating(key,value)
            await h.read()
        }
        #expect(h.calls == ["page","page","page","page"])
    }

    @Test func rateLimitTemporarilySuppressesManualRetryAndHidesTheOldCount() async throws {
        let h = Host()
        await h.read()
        h.response = SentryTileTrendTests.data("rateLimited").updating("retryAfter",.number(15))
        await h.read()
        let trend = try #require(SentryTileTrend(h.response,resource:h.resource))
        #expect(h.session.result(for:h.focus) == .received(trend))
        let deadline = try #require(h.session.deadline)
        #expect(deadline.timeIntervalSinceNow <= 15)
        h.response = SentryTileTrendTests.data()
        await h.read()
        #expect(h.calls == ["page","invoke","page","invoke"])
        #expect(h.session.result(for:h.focus,now:deadline) == nil)
        h.session.clear()
        await h.read()
        #expect(h.calls == ["page","invoke","page","invoke","page","invoke"])
    }

    @Test func rateLimitRequiresAValidatedEmptyReceiptForThisProject() async throws {
        let h = Host()
        let receipt = SentryTileTrendTests.data("rateLimited").updating("retryAfter",.number(15))
        await h.read()
        for rejected in [receipt.updating("project",.string("99")),
                         receipt.updating("items",SentryTileTrendTests.data()["items"]),
                         receipt.updating("retryAfter",.number(86401))] {
            h.response = rejected
            await h.read()
            let state = try #require(h.session.result(for:h.focus))
            guard case .failure = state else {
                Issue.record("An invalid limit retained a count or blocked retries")
                return
            }
        }
        h.response = receipt
        let generic = ServiceWidgetSession()
        await generic.load(h.client,binding:h.widget,scope:{ h.focus?.lease })
        let snapshot = try #require(generic.snapshot)
        #expect(snapshot.data.isEmpty)
        #expect(!snapshot.failures.isEmpty)
        h.duringRead = { [unowned h] in h.visible = false }
        await h.read()
        #expect(h.session.deadline == nil)
    }

    @Test func aLaterReadWinsEvenAfterReturningToSameAccount() async throws {
        let h = Host()
        h.duringRead = { [unowned h] in
            h.duringRead = nil
            h.session.clear()
            h.response = SentryTileTrendTests.data("partial")
            await h.read()
        }
        await h.read()
        let trend = try #require(SentryTileTrend(h.response,resource:h.resource))
        #expect(h.session.result(for:h.focus) == .received(trend))
        #expect(h.calls == ["page","invoke","page","invoke"])
        h.session.clear()
        #expect(h.session.result(for:h.focus) == nil)
    }
}

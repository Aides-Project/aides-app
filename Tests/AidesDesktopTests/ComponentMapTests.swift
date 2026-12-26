import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMapTests {
    typealias J = ComponentJSON
    @MainActor
    final class Fixture {
        let origin = UUID(), area = UUID(), mac = PairedDevice(name:"Synthetic")
        var target: UUID { mac.id }
        var descriptor: J?
        var locales: J = .object([:])
        var spoof = false
        var requests = [ComponentClient.Payload]()
        var next: J = .object(["status":.string("denied")])
        var enabled = ["search","open","locate"]
        var binding: J {
            .object(["id":.string("page"),"area":.string(area.uuidString),"kind":.string("view"),
                "installation":.string("demo"),"entry":.string("places"),"enabled":.bool(true),
                "connector":.string("grant"),"connectorVersion":.number(2),"version":.number(1)])
        }

        func page() throws -> ComponentPage {
            let actions = enabled.map { name -> J in
                let fields = Dictionary(uniqueKeysWithValues:MapControl.fields[name]!.map { ($0,J.string("$state." + $0)) })
                return .object(["id":.string(name),"operation":.string(name),"input":.object(fields)])
            }
            let keys = Set(enabled.flatMap { MapControl.fields[$0]! })
            let fields = Dictionary(uniqueKeysWithValues:keys.map { ($0,J.string("")) })
            return try ComponentPage(.object(["title":.string("@l10n:title"),"presentationVersion":.number(4),
                "layout":.array([.object(["type":.string("map"),"title":.string("@l10n:title")])]),
                "actions":.array(actions),"state":.object(fields)]),
                tables:["en":.object(["title":.string("Map")]),"fr":.object(["title":.string("Carte")])],
                preferences:["fr"])
        }

        func operation(_ name: String) -> J {
            let route = AppleRoute.resolve(profile:MapControl.profile,operation:name)!
            return .object(["id":.string(name),"resources":.array([.string("apple")]),
                "effects":.array(route.effects.map(J.string)),"availability":.array([.string("view")]),
                "input":.object(["type":.string("object"),"additionalProperties":.bool(false)]),
                "output":.object(["type":.string("object")]),"execution":.object(["version":.number(1),
                    "profile":.object(["id":.string(route.profile)]),"action":.string(route.action),
                    "capability":.string("apple"),"adapter":.string("host")])])
        }

        lazy var client = ComponentClient(area:area) { [unowned self] body in
            if body["action"] == .string("catalog") {
                let capabilities = J.object(["apple":.number(1)])
                let item = J.object(["id":.string("demo"),"source":.string("github"),"official":.bool(true),
                    "hostRequirements":capabilities,"locales":locales,"presentations":.object(["view.places":.number(4)]),
                    "connectors":.object(["places":descriptor ?? .object(["operations":.array(enabled.map(operation))])])])
                let grant = J.object(["id":.string("grant"),"installation":.string("demo"),
                    "area":.string(area.uuidString),"kind":.string("connector"),"entry":.string("places"),
                    "enabled":.bool(true),"version":.number(2),"resources":.array([.string("apple")]),
                    "operations":.array(enabled.map(J.string)),"apple":.object([
                        "actions":.array(enabled.map(J.string)),"revision":.number(2),
                        "profile":.string(MapControl.profile),"label":.string("Maps"),"device":.string(target.uuidString)])])
                return .object(["revision":.number(1),"installations":.array([item]),"bindings":.array([binding,grant]),
                    "hostCapabilities":capabilities,"workspaceID":.string(UUID().uuidString)])
            }
            requests.append(body)
            guard let op = body["operation"] else { return next }
            return .object(["status":.string("waiting"),"summary":.string("Review"),"pickup":.bool(true),
                "approval":body["requestID"]!,"originDevice":.string(origin.uuidString),
                "executionDevice":.string((spoof ? origin : target).uuidString),"review":.object(["operation":op])])
        }

        func open() async throws -> ComponentMapSession {
            await client.refresh(force:true)
            return try ComponentMapSession(client:client,binding:binding,page:page(),origin:origin,connected:{ _ in true })
        }

        func idle(_ session: ComponentMapSession) async throws {
            for _ in 0..<100 where session.busy { try await Task.sleep(for:.milliseconds(5)) }
            try #require(!session.busy)
        }
    }

    @Test func clearingTheSearchDraftKeepsTheRouteAndDoesNotRequestMaps() async throws {
        let fixture = Fixture()
        let session = try await fixture.open()
        defer { session.close() }
        let start = try #require(MapPoint.manual("10", "11"))
        let end = try #require(MapPoint.manual("12", "13"))
        session.draft.endpoint = .from
        session.draft.choose(start)
        session.draft.endpoint = .to
        session.draft.choose(end)
        session.draft.apply(.route([start, end], meters: 200, seconds: 120))
        let before = session.draft
        session.draft.query = "公园"
        #expect(session.draft.input("search") != nil)
        session.draft.query = ""
        try await fixture.idle(session)
        #expect(session.draft.input("search") == nil)
        #expect(session.draft == before)
        #expect(fixture.requests.isEmpty)
    }

    @Test func deniedLocationKeepsManualPathAndNoAutomaticCalls() async throws {
        let fixture = Fixture()
        let session = try await fixture.open()
        #expect(session.page.title == "Carte")
        #expect(fixture.requests.isEmpty)
        session.perform("locate")
        session.perform("locate")
        try await fixture.idle(session)
        #expect(fixture.requests.count == 1)
        #expect(fixture.requests.first?["readOnly"] == .bool(false))
        #expect(fixture.requests.first?["input"] == .object([:]))
        fixture.next = .object(["status":.string("failed"),"appleFailure":.string("unauthorized")])
        session.decide(try #require(session.pending),allow:true)
        try await fixture.idle(session)
        #expect(!session.locked && session.message != nil)
        #expect(session.draft.to == nil)
        let point = try #require(MapPoint.manual(" 10,5 ","-7.4"))
        session.draft.choose(point)
        #expect(fixture.requests.count == 2)
        session.perform("open")
        try await fixture.idle(session)
        #expect(fixture.requests.last?["input"] == .object(["to":point.json]))
        session.decide(try #require(session.pending),allow:false)
        try await fixture.idle(session)
        #expect(fixture.requests.last?["allow"] == .bool(false))
    }

    @Test func equalNamesStayDistinctAndRevocationBlocksLatePickup() async throws {
        let fixture = Fixture()
        let session = try await fixture.open()
        session.draft.query = "Park"
        session.perform("search")
        try await fixture.idle(session)
        let pending = try #require(session.pending)
        let rows: [J] = [1,2].map { latitude in
            .object(["name":.string("Park"),"address":.string(""),
                "point":MapPoint(latitude:latitude,longitude:42)!.json])
        }
        fixture.next = .object(["status":.string("ok"),"data":.object(["items":.array(rows)])])
        await session.pickup(pending,interval:.milliseconds(1))
        try await fixture.idle(session)
        #expect(session.draft.places.count == 2)
        #expect(session.draft.to == nil)
        #expect(fixture.requests.last?["pickup"] == .bool(true))
        session.perform("search")
        try await fixture.idle(session)
        let late = try #require(session.pending)
        fixture.client.invalidate()
        await session.pickup(late,interval:.milliseconds(1))
        #expect(!session.current && session.draft.places.isEmpty)
        session.close()
        #expect(session.draft == MapDraft())
    }

    @Test func substitutedDeviceAndMissingLocationActionAreRejected() async throws {
        let fixture = Fixture()
        fixture.enabled = ["search"]
        fixture.spoof = true
        let session = try await fixture.open()
        session.perform("locate")
        #expect(fixture.requests.isEmpty)
        session.draft.query = "Park"
        session.perform("search")
        try await fixture.idle(session)
        #expect(session.pending == nil && session.message != nil)
    }

    @Test func lostLocationCapabilityClearsTheOldFixWithoutBlockingManualHandoff() async throws {
        let fixture = Fixture()
        let session = try await fixture.open()
        let previous = try #require(MapPoint.manual("10", "11"))
        fixture.next = .object(["status":.string("ok"), "data":.object(["point":previous.json])])
        session.perform("locate")
        try await fixture.idle(session)
        session.decide(try #require(session.pending),allow:true)
        try await fixture.idle(session)
        #expect(session.draft.to == previous && session.expires != nil)

        // An authorization change can remove locate from the capabilities
        // before the adapter itself is even entered.
        fixture.next = .object(["status":.string("failed"), "appleFailure":.string("unsupported")])
        session.perform("locate")
        try await fixture.idle(session)
        session.decide(try #require(session.pending),allow:true)
        try await fixture.idle(session)
        #expect(session.draft == MapDraft() && session.expires == nil)
        session.perform("open")
        try await fixture.idle(session)
        #expect(fixture.requests.count == 4)

        let manual = try #require(MapPoint.manual("20","22"))
        session.draft.choose(manual)
        session.perform("open")
        try await fixture.idle(session)
        #expect(fixture.requests.last?["input"] == .object(["to":manual.json]))
        fixture.next = .object(["status":.string("unknown"), "appleFailure":.string("unknown")])
        session.decide(try #require(session.pending),allow:true)
        try await fixture.idle(session)
        session.clear()
        session.draft.choose(manual)
        session.perform("open")
        try await fixture.idle(session)
        #expect(session.uncertain && fixture.requests.count == 6)
    }

    @Test func routeInvalidationAndChatRestrictions() throws {
        var draft = MapDraft()
        for invalid in ["91","0x1",".","-","1e2","NaN","∞"] { #expect(MapPoint.manual(invalid,"8") == nil) }
        let start = try #require(MapPoint.manual("40","120"))
        let end = try #require(MapPoint.manual("40.3","120"))
        draft.choose(end)
        draft.endpoint = .from
        draft.choose(start)
        #expect(draft.input("route")?["from"] == start.json)
        let value = J.object(["points":.array([start.json,end.json]),"meters":.number(42),"seconds":.number(22)])
        draft.apply(try #require(MapProjection(operation:"route",data:value)))
        #expect(draft.route != nil)
        draft.mode = "driving"
        #expect(draft.route == nil)
        let task = UUID()
        let card = J.object(["task":.string(task.uuidString),"device":.string(UUID().uuidString),
            "ttl":.number(8),"operation":.string("route"),"data":value])
        #expect(ChatMapCard(card,task:task) != nil)
        #expect(ChatMapCard(card,task:UUID()) == nil)
        #expect(ChatMapCard(card.updating("ttl",.number(0)),task:task) == nil)
        #expect(ChatMapCard(card.updating("operation",.string("locate")),task:task) == nil)
        #expect(ChatMapCard(card.updating("url",.string("x")),task:task) == nil)
    }
}

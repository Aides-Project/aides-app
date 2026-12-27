import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
final class LogFixture {
    typealias JSON = ComponentJSON
    let area = UUID()
    var kind = "view"
    var revision = 1
    var linkedVersion = 2
    var enabled = true
    var hidden = false
    var window: Int?
    var granted = ["list", "page", "summary", "extract"]
    var restrictions = ["read"]
    var widget: Bool { kind == "widget" }
    var reply: (ComponentClient.Payload) throws -> ComponentJSON = { _ in throw ServerError.invalidResponse }
    var requests = [ComponentClient.Payload]()

    var binding: JSON {
        .object(["id": .string("reader"), "installation": .string("package"), "area": .string(area.uuidString),
                 "kind": .string(kind), "entry": .string(widget ? "errors" : "viewer"), "version": .number(3),
                 "connector": .string("selected"), "connectorVersion": .number(2), "enabled": .bool(true),
                 "configuration": .object([:]).updating("window", window.map { .number(Double($0)) }),
                 "widgetLayout": .object(["hidden": .bool(hidden)])])
    }

    static func operation(_ id: String, _ kind: String, _ verb: String) -> JSON {
        .object(["id": .string(id), "effects": .array([.string("read")]), "resources": .array([.string("logs")]),
                 "availability": .array([.string(kind)]), "execution": .object([
                    "adapter": .string("host"), "version": .number(1), "capability": .string("file"),
                    "action": .string(verb), "profile": .object(["id": .string("logs." + id)])])])
    }

    var definition: JSON = .object(["operations": .array([
        operation("list","view","list"), operation("page","view","read"), operation("summary","widget","list")
    ])])
    var tables: [String: JSON] = [:]
    var page: JSON = .object(["title": .string("Fixture"), "layout": .array([.object(["type": .string("text")])]),
        "dataSources": .array([.object(["id": .string("files"), "operation": .string("list")])]),
        "actions": .array([.object(["id": .string("rows"), "operation": .string("page")])])])

    var catalog: JSON {
        let link = JSON.object(["area": .string(area.uuidString), "installation": .string("package"),
            "kind": .string("connector"), "entry": .string("logs"), "id": .string("selected"),
            "enabled": .bool(enabled), "version": .number(Double(linkedVersion)),
            "operations": .array(granted.map(JSON.string)), "resources": .array([.string("logs")]),
            "fileSelections": .object(["source": .object(["actions": .array(restrictions.map(JSON.string))])])])
        let item = JSON.object(["id": .string("package"), "connectors": .object(["logs": definition]),
                                "locales": .object(tables)])
        return .object(["revision": .number(Double(revision)), "bindings": .array([link, binding]),
                        "installations": .array([item])])
    }

    lazy var client = ComponentClient(area: area) { [unowned self] body in
        switch body["action"] {
        case .string("catalog"): return self.catalog
        case .string("page"): return .object(["page": self.page])
        case .string("invoke"):
            self.requests.append(body)
            return try self.reply(body)
        default: throw ServerError.invalidResponse
        }
    }

    var session: ComponentLogSession? {
        ComponentLogSession(client: client, binding: binding, visible: true, localHost: true)
    }

    func load(_ path: String) throws {
        func read(_ relative: String) throws -> JSON {
            let url = URL(fileURLWithPath: path).appending(path: relative)
            return try JSONDecoder().decode(JSON.self, from: Data(contentsOf: url))
        }
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: path))
        definition = try unpacked.connector("logs")
        page = try widget ? unpacked.liveWidget("errors") : read("views/viewer.json")
        tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json")]
    }
}

@MainActor
struct ComponentLogAccessTests {
    @Test func hostAndFrozenGrantAreMandatory() async throws {
        let f = LogFixture()
        await f.client.refresh()
        #expect(f.client.usesLogs(f.binding))
        #expect(f.session?.action == "page")
        #expect(ComponentLogSession(client: f.client, binding: f.binding, visible: false, localHost: true) == nil)
        #expect(ComponentLogSession(client: f.client, binding: f.binding, visible: true, localHost: false) == nil)
        #expect(ComponentLogSession(client:f.client,binding:f.binding,visible:true,localHost:false,pairedRead:true) != nil)
        #expect(ComponentLogSession(client:f.client,binding:f.binding,visible:false,localHost:false,pairedRead:true) == nil)
        #expect(ComponentLogAccess.actions(folder: true) == ["list", "read"])
        #expect(ComponentLogAccess.actions(folder: false) == ["read"])
        for state in ["disabled", "replaced", "revoked", "write", "transfer", "scope", "hidden", "widget"] {
            f.revision += 1
            f.enabled = state != "disabled"
            f.linkedVersion = state == "replaced" ? 3 : 2
            f.granted = state == "revoked" ? ["list"] : ["list", "page", "summary"]
            f.restrictions = state == "transfer" ? ["read","transfer"] : ["read"]
            f.kind = ["hidden","widget"].contains(state) ? "widget" : "view"
            f.hidden = state == "hidden"
            let op = LogFixture.operation("page","view","read")
            f.definition = f.definition.updating("operations", .array([
                LogFixture.operation("list","view","list"), LogFixture.operation("summary","widget","list"),
                state == "write" ? op.updating("effects", .array([.string("write")])) :
                    state == "scope" ? op.updating("resources", .array([.string("files")])) : op
            ]))
            await f.client.refresh(force: true)
            #expect(f.client.usesLogs(f.binding))
            #expect((f.session != nil) == (state == "widget"))
        }
        #expect(f.requests.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LOG_PACKAGE"] != nil))
    func installedDeclarations() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LOG_PACKAGE"])
        for kind in ["view", "widget"] {
            let f = LogFixture()
            f.kind = kind
            try f.load(path)
            await f.client.refresh()
            let active = try #require(f.session)
            #expect(f.client.usesLogs(f.binding))
            for language in ["en","zh-Hans"] {
                let page = try ComponentPage(f.page, tables: f.tables, preferences: [language])
                #expect(active.accepts(page))
                #expect(!page.title.isEmpty)
                #expect(page.copy.message("ui.log.tail") != nil)
            }
        }
    }
}

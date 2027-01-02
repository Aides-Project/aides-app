import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// The synthetic transport accepts only the one requested binding and
/// receipt. The identity lease has no usable network transport.
@MainActor
final class PageApprovalFixture {
    typealias JSON = ComponentJSON
    let area = UUID(), sibling = UUID(), page = UUID(), connector = UUID()
    let workspaceID = UUID(), key = UUID()
    let laptop = PairedDevice(name: "Laptop A"), desktop = PairedDevice(name: "Desktop")
    let reviewer = PairedDevice(name: "Laptop B")
    var proof = String(repeating: "b", count: 64)
    var itemVersion = "v1"
    let project: UUID?
    var deadline = Date.now.addingTimeInterval(240)
    var enabled = true
    var hidden = false
    var translation = false
    var widget = false
    var widgetHidden = false
    private let generation = UUID()
    var repeated = false
    var otherProject = false
    var version = 1
    var loseResponse = false
    var unknown = false
    var corrupt: String?
    var duringInspection: (() -> Void)?
    var origin: UUID
    private(set) var status = "waiting"
    private(set) var requests: [ComponentClient.Payload] = []
    var result: JSON?

    init(project: UUID? = UUID()) {
        self.project = project
        self.origin = laptop.id
    }

    var decisions: [ComponentClient.Payload] { requests.filter { $0["allow"] != nil } }
    var actions: [String] { requests.compactMap { $0["action"]?.stringValue } }
    var scope: JSON? { project.map { .string($0.uuidString) } }
    var operation: String { translation ? "translate" : "create" }
    var effects: [JSON] { translation ? [.string("execute"), .string("outbound")] : [.string("create")] }
    var package: JSON {
        let id = "op." + operation
        let en = JSON.object([id: .string(translation ? "Translate selection" : "Create meeting")])
        let zh = JSON.object([id: .string(translation ? "翻译所选内容" : "创建会议")])
        let declaration = JSON.object(["id": .string(operation), "name": .string("@l10n:" + id), "effects": .array(effects)])
        return .object(["id": .string("fixture"), "source": .string("local"),
            "generation": .string(generation.uuidString), "memberAreas": .array([.string(area.uuidString)]),
            "connectors": .object(["source": .object(["operations": .array([declaration])])]),
            "locales": .object(["en": en, "zh-Hans": zh])])
    }

    var common: JSON {
        let projects: [JSON] = otherProject ? [.string(sibling.uuidString)] : scope.map { [$0, .string(sibling.uuidString)] } ?? []
        return .object(["area": .string(area.uuidString), "installation": .string("fixture"),
            "version": .number(Double(version)), "enabled": .bool(enabled), "projects": .array(projects)])
    }

    var binding: JSON {
        let row = common.updating("kind", .string(widget ? "widget" : "view")).updating("id", .string(page.uuidString))
            .updating("connector", .string(connector.uuidString)).updating("connectorVersion", .number(Double(version)))
            .updating("name", .string(translation ? "Selection" : "Meetings"))
        return widget ? row.updating("widgetLayout", cards.first) : row
    }

    private var cards: [JSON] {
        [WidgetGridSize.small, .large].enumerated().map { index, size in
            .object(["id": .string(WidgetGridItem.instanceID(bindingID: page.uuidString, size: size)),
                     "binding": .string(page.uuidString), "generation": .string(generation.uuidString),
                     "version": .number(Double(version)), "placeholder": .bool(false), "hidden": .bool(widgetHidden),
                     "size": .string(size.rawValue), "name": .string(""),
                     "row": .number(0), "column": .number(Double(index))])
        }
    }

    var catalog: JSON {
        let source = common.updating("kind", .string("connector")).updating("id", .string(connector.uuidString))
            .updating("entry", .string("source")).updating("operations", .array([.string(operation)]))
            .updating("enabled", .bool(!hidden)).updating("name", .string(translation ? "Model Demo" : "Calendar"))
        let pages = repeated ? [binding, binding, source] : [binding, source]
        let catalog = JSON.object(["revision": .number(Double(version)), "workspaceID": .string(workspaceID.uuidString),
                                   "bindings": .array(pages), "installations": .array([package])])
        guard widget else { return catalog }
        let revision = JSON.number(widgetHidden ? 2 : 1)
        return catalog.updating("widgetRevision", revision).updating("widgetGrid", .object([
            "version": .number(3), "areaRevision": revision, "columns": .number(4), "items": .array(cards)
        ]))
    }

    var inspection: JSON {
        let target = translation ? "Model Demo" : "Calendar"
        let detail = JSON.object(["operation": .string(operation), "target": .string(target), "effects": .array(effects),
            "account": .string(translation ? "Synthetic" : ""), "arguments": .string("{}"),
            "resources": .array(translation ? [.string("Selection")] : [])])
        let summary = translation ? "translate\nexecute, outbound\nModel Demo\nSynthetic\nSelection\n{}" : "create\ncreate\nCalendar\n\n\n{}"
        let response = JSON.object(["status": .string(status), "summary": .string(summary), "review": detail,
            "reviewDigest": .string(proof), "originDevice": .string(origin.uuidString), "executionDevice": .string(desktop.id.uuidString)])
        return corrupt.map { response.updating($0, .string(UUID().uuidString)) } ?? response
    }

    lazy var client = makeClient()

    func makeClient() -> ComponentClient {
        ComponentClient(area: area, project: project) { [unowned self] fields in
            try self.reply(fields)
        }
    }

    private func reply(_ fields: ComponentClient.Payload) throws -> JSON {
        requests.append(fields)
        #expect(fields["area"] == .string(area.uuidString) && fields["project"] == scope)
        if fields["action"] == .string("catalog") { return catalog }
        if widget, translation, fields["action"] == .string("invoke") {
            try #require(fields["requestID"] == .string(key.uuidString) && fields["binding"] == binding["id"])
            try #require(fields["version"] == binding["version"] && fields["operation"] == .string(operation))
            try #require(fields["source"] == .string("translate-button") && fields["readOnly"] == .bool(false))
            try #require(fields["input"] == .object([:]) && fields["approval"] == nil && fields["allow"] == nil)
            return inspection.updating("reviewDigest", nil).updating("approval", .string(key.uuidString))
        }
        #expect(fields["approval"] == .string(key.uuidString) && fields["binding"] == binding["id"])
        #expect(fields["version"] == binding["version"] && fields["input"] == nil && fields["device"] == nil)
        switch fields["action"] {
        case .string("approve"):
            if project != nil { #expect(fields["workspaceID"] == .string(workspaceID.uuidString)) }
            #expect(fields["hostCapabilities"] == HostCapability.advertisement && fields["presentationVersion"] != nil)
            #expect(fields["cancel"] == nil)
            if fields["inspect"] == .bool(true) {
                #expect(fields["allow"] == nil && fields["reviewDigest"] == nil && fields["pickup"] == nil)
                duringInspection?()
                return inspection
            }
            if fields["pickup"] == .bool(true) {
                #expect(fields["allow"] == nil && fields["reviewDigest"] == nil)
                defer { result = nil }
                return JSON.object(["status": .string(status)]).updating("data", result)
            }
            #expect(fields["reviewDigest"] == .string(proof) && fields["inspect"] == nil && fields["pickup"] == nil)
            let allowed = try #require(fields["allow"]?.boolValue as Bool?)
            #expect(status == "waiting")
            status = allowed ? "ok" : "denied"
            if loseResponse { throw URLError(.networkConnectionLost) }
            return .object(["status": .string(status)])
        case .string("pageStatus"):
            let expected: Set<String> = ["action", "area", "workspaceID", "binding", "version", "approval"]
            #expect(Set(fields.keys) == (project == nil ? expected : expected.union(["project"])))
            #expect(fields["workspaceID"] == .string(workspaceID.uuidString))
            if unknown { throw ServerError.invalidResponse }
            return .object(["status": .string(status)])
        default:
            Issue.record("Unexpected request outside the selected component operation")
            throw ServerError.invalidResponse
        }
    }

    var item: HomeAgentItem {
        var value = HomeAgentItem(id: "home-request", version: itemVersion, kind: .approval)
        value.areaID = area
        value.projectID = project
        value.pageID = page
        value.receiptID = key
        value.expiresAt = deadline
        value.expiresWithApproval = true
        return value
    }

    #if DEBUG
    let workspace = Workspace(preview: true)

    func publish(_ items: [HomeAgentItem]) {
        var home = HomeAgentSnapshot(workspaceID: workspaceID, revision: 1)
        home.items = items
        workspace.home.preview(home)
    }

    func open() throws -> HomeComponentApproval {
        let requests = ConnectionRequests(revoked: {})
        requests.invalidate()
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                                credential: .init(token: "synthetic", deviceID: reviewer.id), requests: requests)
        workspace.previewPeer(peer, cursor: .init(workspaceID: workspaceID, generation: UUID(), position: 0))
        workspace.previewConnection(.init(mode: .remote("https://fixture.example.invalid")))
        workspace.isConnected = true
        workspace.state.areas = [Area(id: area, name: "Reading", icon: .book, sortOrder: 0)]
        workspace.state.devices = [laptop, desktop, reviewer]
        workspace.files.board.host = desktop.id
        if let project {
            workspace.state.projects = [Project(name: "Planning", areaID: area, id: project),
                                        Project(name: "Planning", areaID: area, id: sibling)]
        }
        publish([item])
        return HomeComponentApproval(workspace: workspace, item: item, client: client)
    }
    #endif

    func recordDelivery() {
        status = "ok"
        result = .object(["items": .array([])])
    }
}

@MainActor
struct ComponentReceiptTests {
    @Test(arguments: [false, true])
    func receiptReadRequiresAnExactBindingAndATerminalStatus(_ project: Bool) async throws {
        let host = PageApprovalFixture(project: project ? UUID() : nil)
        let id = ComponentJSON.string(host.key.uuidString)
        await host.client.refresh()
        let old = host.binding
        #expect(await host.client.confirmedStatus(of: id, for: old) == nil)
        #expect(host.actions == ["catalog", "pageStatus"])
        host.recordDelivery()
        #expect(await host.client.confirmedStatus(of: id, for: old) == "ok")
        host.version += 1
        await host.client.refresh(force: true)
        #expect(await host.client.confirmedStatus(of: id, for: old) == nil)
        #expect(host.actions == ["catalog", "pageStatus", "pageStatus", "catalog"])
        #expect(host.decisions.isEmpty && host.result != nil)
    }
}

@Test func operationReviewRequiresExactFieldsIncludingNewlines() throws {
    let summary = "list\nexecute, read\n/bin/ls -1\n/sample\nShared\nproject\n{}"
    let detail = ComponentJSON.object([
        "operation": .string("list"), "effects": .array([.string("execute"), .string("read")]),
        "target": .string("/bin/ls -1\n/sample"), "account": .string("Shared"),
        "resources": .array([.string("project")]), "arguments": .string("{}")
    ])
    let checked = try #require(OperationReview(summary: summary, detail: detail))
    #expect(checked.destination == "/bin/ls -1\n/sample")
    #expect(OperationReview(summary: summary, detail: nil) == nil)
    #expect(OperationReview(summary: summary, detail: detail.updating("account", .string("Other"))) == nil)
}

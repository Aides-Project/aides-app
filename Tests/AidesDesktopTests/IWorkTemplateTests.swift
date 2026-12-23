import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct IWorkTemplateTests {
    typealias JSON = ComponentJSON
    let a = JSON.object(["id": .string("token-A"), "name": .string("Report")])
    let b = JSON.object(["id": .string("token-B"), "name": .string("Report")])
    var result: JSON { .object(["items": .array([a, b]), "next": .number(22)]) }

    @MainActor
    final class Fixture {
        let area = UUID()
        let device = UUID()
        let host = UUID()
        let profile: String
        let field: String
        let page: ComponentPage
        let operations: JSON
        var allowed = ["templates", "create"]
        var revision = 1
        var paired = true
        var granted = true
        var online = true
        var requests = [ComponentClient.Payload]()
        var binding: JSON {
            .object(["id": .string("view"), "kind": .string("view"), "enabled": .bool(true),
                "installation": .string("test"), "area": .string(area.uuidString), "version": .number(1),
                "connector": .string("grant"), "connectorVersion": .number(1), "entry": .string("view")])
        }

        init(_ profile: String, page: ComponentPage? = nil, operations: JSON? = nil) throws {
            self.profile = profile
            let key = profile == "apple.keynote" ? "theme" : "template"
            field = key
            self.page = try page ?? ComponentPage(.object([
                "title": .string("New"), "layout": .array([.object(["type": .string("text")])]),
                "state": .object(["offset": .number(20), key: .string("")]),
                "actions": .array([
                    .object(["id": .string("templates"), "operation": .string("templates"),
                             "input": .object(["offset": .string("$state.offset")])]),
                    .object(["id": .string("create"), "operation": .string("create"),
                             "input": .object([key: .string("$state." + key)])])
                ])
            ]))
            self.operations = operations ?? .object(["operations": .array(["templates", "create"].map { name in
                let route = AppleRoute.resolve(profile: profile, operation: name)!
                return JSON.object([
                    "id": .string(name), "resources": .array([.string("apple")]),
                    "effects": .array(route.effects.map(JSON.string)), "availability": .array([.string("view")]),
                    "input": .object(["type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)]),
                    "output": .object(["type": .string("object")]),
                    "execution": .object(["version": .number(1), "profile": .object(["id": .string(profile)]),
                        "action": .string(route.action), "capability": .string("apple"), "adapter": .string("host")])
                ])
            })])
        }

        lazy var client = ComponentClient(area: area) { [unowned self] body in
            guard body["action"] == .string("catalog") else {
                requests.append(body)
                throw ServerError.invalidResponse
            }
            let ids = JSON.array(allowed.map(JSON.string))
            let grant = JSON.object([
                "id": .string("grant"), "kind": .string("connector"), "enabled": .bool(true),
                "installation": .string("test"), "area": .string(area.uuidString), "entry": .string("service"),
                "version": .number(1), "operations": ids, "resources": .array([.string("apple")]),
                "apple": granted ? .object(["profile": .string(profile), "actions": ids, "device": .string(device.uuidString),
                                  "label": .string("Demo"), "revision": .number(Double(revision))]) : .null])
            let item = JSON.object(["id": .string("test"), "connectors": .object(["service": operations])])
            return .object(["revision": .number(Double(revision)), "installations": .array([item]),
                            "bindings": .array([binding, grant])])
        }

        func source(reset: Int = 0) async throws -> IWorkTemplateSource {
            await client.refresh(force: true)
            return try #require(IWorkTemplateSource(page: page, binding: binding, client: client, online: online,
                reset: reset, host: host, device: device, paired: { self.paired && $0 == self.device }))
        }

        func submitted() throws -> ComponentActionForm {
            var form = ComponentActionForm()
            form.fields = try #require(page.content["state"])
            _ = try form.begin(#require(page.action("templates")), row: .null, data: [:])
            return form
        }
    }

    @Test(arguments: ["apple.pages", "apple.numbers", "apple.keynote"])
    func onlySelectAnApprovedRowAndClearWithoutExecuting(_ profile: String) async throws {
        let fixture = try Fixture(profile)
        let source = try await fixture.source()
        #expect(source.browse && source.create && source.field == fixture.field)
        var form = try fixture.submitted()
        var choice = IWorkTemplateChoice()
        #expect(throws: ServerError.self) {
            try choice.accept(result, approval: nil, source: source, form: form)
        }
        try choice.accept(result, approval: .string(UUID().uuidString), source: source, form: form)
        #expect(choice.selected == nil)
        form.result = result
        let row = try #require(choice.list?.rows.last)
        #expect(row.title == "22 · Report")
        let injected = IWorkTemplateList.Row(id: "forged", name: row.name, position: row.position)
        #expect(!choice.select(injected, source: source, form: &form))
        form.result = result.updating("items", .array([a]))
        #expect(!choice.select(row, source: source, form: &form))
        form.result = result
        #expect(choice.select(row, source: source, form: &form))
        #expect(form.fields.text(source.field) == "token-B")
        #expect(form.result == nil && choice.list == nil && form.actionID == nil)
        #expect(!choice.select(row, source: source, form: &form))
        let input = try form.begin(#require(fixture.page.action("create")), row: .null, data: [:])
        #expect(input == .object([source.field: .string("token-B")]))
        #expect(choice.permits(input, source: source))
        #expect(!choice.permits(input.updating(source.field, .string("token-A")), source: source))
        #expect(choice.select(nil, source: source, form: &form))
        #expect(choice.permits(.object([source.field: .string("")]), source: source))
        #expect(form.fields.text(source.field) == "" && fixture.requests.isEmpty)
    }

    @Test func sourceChangesOrMissingGrantsCannotReuseSelection() async throws {
        let fixture = try Fixture("apple.pages")
        let source = try await fixture.source()
        var form = try fixture.submitted()
        var choice = IWorkTemplateChoice()
        try choice.accept(result, approval: .string(UUID().uuidString), source: source, form: form)
        form.result = result
        let row = try #require(choice.list?.rows.last)
        let other = try await fixture.source(reset: 2)
        #expect(!choice.select(row, source: other, form: &form))
        #expect(choice.select(row, source: source, form: &form))
        #expect(!choice.permits(form.fields, source: other))
        choice.invalidate(source.field, form: &form)
        #expect(choice.selected == nil && form.fields.text(source.field).isEmpty && form.fields["offset"] == .number(20))
        fixture.paired = false
        let unpaired = try await fixture.source()
        #expect(!unpaired.browse && !unpaired.create)
        fixture.paired = true
        fixture.online = false
        let offline = try await fixture.source()
        #expect(!offline.browse && !offline.create)
        fixture.online = true
        fixture.allowed = ["create"]
        let blank = try await fixture.source()
        #expect(!blank.browse && blank.create && choice.permits(form.fields, source: blank))
        fixture.granted = false
        let revoked = try await fixture.source()
        #expect(!revoked.create && !revoked.browse)
        fixture.granted = true
        fixture.revision = 2
        let stale = try await fixture.source()
        #expect(!stale.browse && !stale.create)
    }

    @Test func rejectPartialDuplicateInvalidAndOversizedLists() {
        #expect(IWorkTemplateList(result.updating("partial", .bool(true)), offset: 20) == nil)
        #expect(IWorkTemplateList(result.updating("next", .number(20)), offset: 20) == nil)
        for items in [[a,a], [a.updating("id", .string(""))], [a.updating("name", .string("x\n"))],
                      (0...20).map { a.updating("id", .string(String($0))) }] {
            #expect(IWorkTemplateList(.object(["items": .array(items)]), offset: 0) == nil)
        }
    }
}

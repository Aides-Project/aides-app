import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CardDAVPageTests {
    typealias J = ComponentJSON
    let selected = J.object(["id": .string("opaque-a"), "name": .string("Same"), "organization": .string("Team"),
                             "writable": .bool(true)])
    let saved = J.object(["verified": .bool(true)])

    func operation(_ id: String, action: String = "read") -> J {
        .object(["id": .string(id), "connection": .string("carddav"), "availability": .array([.string("view")]),
                 "execution": .object(["adapter": .string("host"), "capability": .string("service"),
                                       "profile": .object(["id": .string("carddav")]), "action": .string(action)])])
    }

    func page() throws -> ComponentPage {
        let definition = """
        {"title":"Contacts","presentationVersion":2,"state":{"edit":false},
        "actions":[{"id":"emails","operation":"emails","input":{"id":"$row.id"}},
                   {"id":"phones","operation":"phones","input":{"id":"$row.id"}},
                   {"id":"duplicates","operation":"duplicates","input":{"name":"$state.name"}},
                   {"id":"rename","operation":"update","input":{"id":"$row.id"}}],
        "layout":[{"type":"result","action":"rename","fields":["verified"]}]}
        """
        return try ComponentPage(JSONDecoder().decode(J.self, from: Data(definition.utf8)))
    }

    @Test func sameNameAndSameVisibleFieldsCannotCarryASelection() throws {
        let page = try page()
        let other = selected.updating("id", .string("opaque-b"))
        let origin = J.object(["name": .string("Same"), "query": .string("Same")])
        #expect(!CardDAVPage.changesSearch(origin, from: origin))
        #expect(CardDAVPage.changesSearch(origin.updating("offset", .number(8)), from: origin))
        #expect(CardDAVPage.changesSearch(origin.updating("resource", .string("other")), from: origin))
        #expect(CardDAVPage.changesSearch(origin.updating("query", .string("y")), from: origin))
        #expect(CardDAVPage.changesSearch(origin.updating("query", .string("é")),
                                          from: origin.updating("query", .string("e\u{301}"))))
        for name in ["phones","emails","duplicates"] {
            var form = ComponentActionForm()
            form.fields = origin
            let action = try #require(page.action(name))
            _ = try form.begin(action, row: name == "duplicates" ? .null : selected, data: [:])
            let receipt = J.object(["items": .array([])])
            form.result = receipt
            let effect = CardDAVPage.received(&form, page: page, operation: operation(name))
            #expect(effect == .keepRead)
            #expect(form.result == receipt && form.fields == origin)
            if CardDAVPage.clearOnSelection(other, detached: nil) { form.clearSubmission() }
            #expect(form.result == nil && form.actionID == nil && form.submittedRow == nil)
        }
        #expect(CardDAVPage.clearOnSelection(nil, detached: nil))
        #expect(!CardDAVPage.clearOnSelection(nil, detached: saved))
        #expect(CardDAVPage.clearOnSelection(other, detached: saved))
    }

    @Test func onlyConfirmedCardDAVWritesDetach() throws {
        let page = try page()
        let action = try #require(page.action("rename"))
        for output in [saved, .object(["verified": .bool(false)]), .null, saved.updating("secret", .string("private"))] {
            var form = ComponentActionForm()
            _ = try form.begin(action, row: selected, data: [:])
            form.result = output
            let op = operation("update", action: "update")
            let other = CardDAVPage.received(&form, page: page, operation: op.updating("connection", .string("contacts")))
            #expect(other == nil)
            let effect = CardDAVPage.received(&form, page: page, operation: op)
            #expect(effect == .refresh(output == saved ? .init(action: "rename") : nil))
            #expect(form.result == nil && form.submittedRow == nil && form.submittedFields == nil)
        }
    }

    static let root = ProcessInfo.processInfo.environment["AIDES_CARDDAV_COMPONENT"]

    @Test(.enabled(if: Self.root != nil))
    func packagedViewMaintainsOnlyLiveRows() throws {
        let root = URL(fileURLWithPath: try #require(Self.root))
        func load(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self, from: Data(contentsOf: root.appending(path: name + ".json")))
        }
        let source = try load("views/carddav")
        let operations = try UnpackedComponentFixture(at: root).connector("carddav").items("operations")
        let tables = try ["en": load("locales/en"), "zh-Hans": load("locales/zh-Hans")]
        for lang in ["en","zh-Hans"] {
            let page = try ComponentPage(source, tables: tables, preferences: [lang])
            #expect(page.title == tables[lang]?.text("view.carddav.name"))
            let table = try #require(page.controls.first { $0.text("source") == "search" && $0.text("type") == "table" })
            let fields = try #require(page.content["state"])
            let selectedFields = ComponentPage.reset(table.items("children"), in: fields, defaults: fields, row: selected)
                .updating("resource", .string("book-a")).updating("query", .string("Same"))
            let other = selected.updating("id", .string("another"))
            let reset = ComponentPage.reset(table.items("children"), in: selectedFields, defaults: fields, row: other)
            #expect(reset == selectedFields)
            #expect(CardDAVPage.clearOnSelection(other, detached: nil))
            for name in ["phones","emails","duplicates","create","separate","rename","reorganize","change"] {
                var form = ComponentActionForm()
                let edit = ["rename": "editName", "reorganize": "editOrganization", "change": "editValue"][name]
                form.fields = selectedFields.updating("name", .string("Same"))
                if let edit {
                    #expect(fields[edit] == .bool(false))
                    form.fields = form.fields.updating(edit, .bool(true)).updating("index", .number(1))
                        .updating("value", .string("new"))
                }
                let action = try #require(page.action(name))
                let op = try #require(operations.first { $0.fieldID == action.text("operation") })
                let creation = op.fieldID == "create"
                if creation { form.result = .object(["review": .string("review-token")]) }
                let row: J = creation || name == "duplicates" ? .null : selected
                let input = try form.begin(action, row: row, data: [:], page: page)
                #expect(input.text("resource") == "book-a")
                if row != .null { #expect(input["id"] == row["id"]) }
                let write = creation || op.fieldID == "update"
                let read = J.object(["items": .array([]), "review": .string("review-token")])
                form.result = write ? saved : read
                let effect = CardDAVPage.received(&form, page: page, operation: op)
                if write {
                    #expect(effect == .refresh(.init(action: name)))
                    #expect(form.result == nil && form.submittedRow == nil)
                    if let edit { #expect(!form.fields.flag(edit)) }
                    #expect(form.fields.text("query") == "Same" && form.fields.text("resource") == "book-a")
                    let collapsed = ComponentPage.reset(table.items("children"), in: form.fields, defaults: fields)
                    #expect(collapsed == form.fields)
                } else {
                    #expect(effect == .keepRead && form.result == read && form.submittedRow == row)
                    if name == "duplicates" {
                        let create = try #require(page.action("create"))
                        #expect(ComponentActionForm.ready(create, result: form.result))
                        form.fields = form.fields.updating("name", .string("Edited"))
                        #expect(!ComponentActionForm.ready(create, result: form.result))
                    }
                }
            }
        }
    }
}

import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct CardDAVAccessTests {
    typealias J = ComponentJSON
    let replay = CardDAVDeliveryTests.Replay()
    let operations = ["search", "phones", "emails", "duplicates", "create", "update"]
    let scopes = ["card.read", "card.phone", "card.email", "card.create", "card.update"]
    let row = CardDAVPageTests().selected

    func access(_ selected: [String], grants: [String]? = nil, service: [String]? = nil,
                book: String = "book-a", active: Bool = true, expired: Bool = false, connector: J? = nil) async throws -> CardDAVAccess {
        let catalog = replay.base.catalog
        let page = replay.source.updating("configuration", .object(["resource": .string(book)]))
        let display = J.array([.string("display")])
        let bindings = catalog.items("bindings").map { item -> J in
            if item["id"] == page["id"] { return page }
            guard item["id"] == page["connector"] else { return item }
            return item.updating("operations", .array(selected.map(J.string)))
                .updating("resources", .array([.string(book)])).updating("resourcePurposes", .object([book: display]))
                .updating("expires", expired ? .number(1) : nil)
        }
        let accounts = catalog.items("connections").map { item -> J in
            guard item.fieldID == replay.account else { return item }
            return item.updating("serviceOperations", .array((service ?? operations).map(J.string)))
                .updating("scopes", .array((grants ?? scopes).map(J.string)))
        }
        let uses = J.object(Dictionary(uniqueKeysWithValues: operations.map { ($0, display) }))
        let installs = try catalog.items("installations").map { item -> J in
            guard item["id"] == page["installation"] else { return item }
            let source = try #require(item["connectors"]?["carddav"])
            let email = try #require(source.items("operations").first { $0.fieldID == "emails" })
            let actions = operations.map { op -> J in
                let action = ["update","create"].contains(op) ? op : "read"
                return email.updating("id", .string(op)).updating("effects", .array([.string(action), .string("outbound")]))
                    .updating("execution", email["execution"]?.updating("action", .string(action)))
            }
            let definition = connector ?? source.updating("operations", .array(actions))
            return item.updating("connectors", .object(["carddav": definition.updating("purposeUses", uses)]))
        }
        let account = J.object(["status": .string(active ? "active" : "revoked")])
        replay.base.catalog = catalog.updating("installations", .array(installs)).updating("bindings", .array(bindings))
            .updating("connections", .array(accounts)).updating("accountAccess", catalog["accountAccess"]?.updating(replay.account, account))
        await replay.client.refresh(force: true)
        return try #require(CardDAVAccess.resolve(replay.client, binding: page))
    }

    @Test func intersectionAndRevocation() async throws {
        let mac = ContactDeliveryTests.Fixture()
        try await mac.setup()
        #expect(CardDAVAccess.resolve(mac.client, binding: mac.source) == nil)
        try await replay.setup()
        let full = try await access(operations)
        #expect(full.allowed == Set(operations))
        let search = try await access(["search"])
        #expect(search.canBrowse && !search.canCreate && !search.canEdit && search.fields.isEmpty)
        let read = try await access(operations, grants: ["card.read"])
        #expect(read.allowed == ["search","duplicates"])
        let limited = try await access(operations, service: ["search","emails"])
        #expect(limited.fields == ["email"] && !limited.canCreate && !limited.canEdit)
        let noRead = try await access(operations, grants: ["card.create","card.email"])
        #expect(noRead.allowed.isEmpty)
        let noReview = try await access(["create"])
        #expect(!noReview.canCreate)
        let system = try await access(operations, book: "system-addressbook")
        #expect(system.canBrowse && !system.canEdit && !system.canCreate)
        let expired = try await access(operations, expired: true)
        #expect(expired == .closed)
        let inactive = try await access(operations, active: false)
        #expect(inactive == .closed)
    }

    @Test func emailOnlyNeverReusesOrSendsPhoneDraft() async throws {
        try await replay.setup()
        let only = try await access(["search","emails","update","create","duplicates"])
        let draft = J.object(["mode": .string("phone"), "phone": .string("123"), "value": .string("456"),
                              "previous": .string("789"), "index": .number(1)])
        let edited = only.editing(draft, previous: draft)
        #expect(edited.text("mode") == "email" && edited["index"] == nil)
        #expect(edited.text("phone").isEmpty && edited.text("value").isEmpty && edited.text("previous").isEmpty)
        let action = J.object(["id": .string("change"), "operation": .string("update")])
        let input = J.object(["id": .string(row.fieldID), "selectedName": .string(row.text("name")), "resource": .string("book-a"), "field": .string("email")])
        let listing = J.object(["items": .array([row])])
        func allows(_ data: J, selected: J, list: J?) -> Bool {
            only.permits(action, input: data, readOnly: false, row: selected, listing: list, prior: nil)
        }
        #expect(allows(input, selected: row, list: listing))
        #expect(!allows(input.updating("field", .string("phone")), selected: row, list: listing))
        #expect(!allows(input.updating("resource", .string("other")), selected: row, list: listing))
        #expect(!allows(input, selected: row, list: nil))
        let locked = row.updating("writable", .bool(false))
        #expect(!allows(input, selected: locked, list: .object(["items": .array([locked])])))
    }

    @Test(.enabled(if: CardDAVPageTests.root != nil))
    func packagedControlsFollowSelection() async throws {
        let root = URL(fileURLWithPath: try #require(CardDAVPageTests.root))
        func load(_ name: String) throws -> J {
            try JSONDecoder().decode(J.self, from: Data(contentsOf: root.appending(path: name + ".json")))
        }
        let definition = try UnpackedComponentFixture(at: root).connector("carddav")
        let tables = try ["en": load("locales/en"), "zh-Hans": load("locales/zh-Hans")]
        try await replay.setup()
        let read = try await access(["search"], connector: definition)
        let create = try await access(["duplicates","create"], connector: definition)
        #expect(create.sources.isEmpty && create.canCreate)
        for language in tables.keys {
            let page = try ComponentPage(load("views/carddav"), tables: tables, preferences: [language])
            let sheet = try #require(page.controls.first { $0.text("type") == "sheet" })
            let table = try #require(page.controls.first { $0.text("type") == "table" })
            let buttons = table.items("children").filter { $0.text("type") == "button" }
            let group = try #require(table.items("children").first { $0.text("visibleWhen") == "writable" })
            #expect(!read.shows(sheet, row: .null, result: nil))
            #expect(read.shows(table, row: .null, result: nil))
            #expect(!read.shows(group, row: row, result: nil))
            #expect(!buttons.contains { read.shows($0, row: row, result: nil) })
            #expect(create.shows(sheet, row: .null, result: nil))
            #expect(!create.shows(table, row: .null, result: nil))
            let inputs = sheet.items("children").filter { $0.text("type") == "input" }
            #expect(inputs.filter { create.shows($0, row: .null, result: nil) }.map(\.fieldID) == ["name","organization"])
            for op in ["phones","emails"] {
                let single = try await access(["search",op,"update"], connector: definition)
                #expect(buttons.filter { single.shows($0, row: row, result: nil) }.map { $0.text("action") } == [op])
                #expect(single.shows(group, row: row, result: nil))
                #expect(!single.shows(group, row: row.updating("writable", .bool(false)), result: nil))
            }
            for separate in [false,true] {
                let review = J.object(["review": .string("token"), "hasDuplicates": .bool(separate)])
                let expected = separate ? "separate" : "create"
                let buttons = sheet.items("children").filter { $0.text("type") == "button" }
                #expect(buttons.filter { create.shows($0, row: .null, result: review) }.map { $0.text("action") } == ["duplicates",expected])
                let action = try #require(page.action(expected))
                var form = ComponentActionForm()
                form.fields = try #require(page.content["state"]).updating("name", .string("Same")).updating("resource", .string("book-a"))
                form.result = review
                let input = try form.begin(action, row: .null, data: [:], page: page)
                func sends(_ data: J, prior: J?) -> Bool {
                    create.permits(action, input: data, readOnly: false, row: .null, listing: nil, prior: prior)
                }
                #expect(sends(input, prior: review))
                #expect(!sends(input, prior: nil))
                #expect(!sends(input.updating("phone", .string("123")), prior: review))
                #expect(!sends(input.updating("separate", .bool(!separate)), prior: review))
            }
        }
    }
}

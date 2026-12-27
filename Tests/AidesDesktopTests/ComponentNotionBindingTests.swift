import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ComponentNotionBindingTests {
    let workspace = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let database = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    let item = "cccccccc-cccc-cccc-cccc-cccccccccccc"
    var page: String { workspace + "/page/" + item }
    var source: String { workspace + "/source/" + database + "/" + item }

    func account(_ scopes: [String]) -> ComponentJSON {
        .object(["id": .string("grant"), "installation": .string("I"), "entry": .string("notion"),
            "name": .string("Studio"), "origin": .string("https://api.notion.com"), "method": .string("token"),
            "declaration": .string("notion"), "scopes": .array(scopes.map(ComponentJSON.string))])
    }

    func operation(_ id: String, _ action: String) -> ComponentJSON {
        .object(["id": .string(id), "connection": .string("notion"), "availability": .array([.string("view")]),
            "effects": .array([.string(action), .string("outbound")]),
            "execution": .object(["adapter": .string("host"), "version": .number(1), "capability": .string("service"),
                "profile": .object(["id": .string("notion")]), "action": .string(action)])])
    }

    var operations: [ComponentJSON] {
        [operation("page","read"), operation("schema","read"), operation("query","read"), operation("blocks","read"),
         operation("createpage","create"), operation("createrecord","create"), operation("append","update"),
         operation("editblock","update"), operation("editproperty","update")]
    }

    func binding(_ resource: String) -> BindingDraft {
        BindingDraft(existing: .object(["installation": .string("I"), "kind": .string("connector"),
            "area": .string(UUID().uuidString), "entry": .string("notion"), "connection": .string("grant"),
            "operations": .array([.string("page")]), "eligible": .bool(true), "resources": .array([.string(resource)])]))
    }

    @Test func onlyOneCanonicalResourceIsAccepted() throws {
        #expect(NotionTarget(resources: [page])?.selector == page)
        #expect(NotionTarget(resources: [source])?.selector == source)
        for invalid in ["", workspace, page + "/", source + "/extra", source.uppercased(), workspace + "/page/*",
                        workspace + "/source/x/" + item, page + "?id=1", page + "\n" + source] {
            #expect(NotionTarget(resources: [invalid]) == nil)
        }
        #expect(NotionTarget(resources: [page, source]) == nil)
        var target = try #require(NotionTarget(resources: [page]))
        target.select(.source)
        #expect(target.item.isEmpty && target.selector == nil && target.workspace == workspace)
        target.edit(\.database, database)
        target.edit(\.item, item)
        #expect(target.selector == source)
        target.edit(\.database, item)
        #expect(target.item.isEmpty && target.selector == nil)
        target.edit(\.workspace, database)
        #expect(target.item.isEmpty && target.database.isEmpty)
        target.edit(\.item, workspace + "/page/" + item)
        #expect(target.selector == nil)
    }

    @Test func changingAccountOrTargetNeverReusesAuthority() throws {
        var draft = binding(page)
        let original = draft.value
        draft.selectNotionAccount("grant")
        #expect(draft.value == original)
        draft.selectNotionTarget(try #require(NotionTarget(resources: [source])))
        #expect(draft.value.strings("resources") == [source])
        #expect(draft.value.strings("operations").isEmpty && !draft.value.flag("eligible"))
        draft = binding(page)
        draft.selectNotionAccount("other")
        #expect(draft.value.text("connection") == "other" && draft.value.strings("resources").isEmpty)
        #expect(draft.value.strings("operations").isEmpty && !draft.value.flag("eligible"))
        draft.selectNotionAccount("")
        #expect(draft.value["connection"] == nil)
    }

    @Test func scopesIntersectWithRoutesAndExactAccount() {
        let read = account(["content.read"])
        let insert = account(["content.read","content.insert"])
        let update = account(["content.read","content.update"])
        let full = account(NotionConnection.permissions)
        let p = binding(page), s = binding(source)
        #expect(p.notionOperations(operations, account: read) == ["page","blocks"])
        #expect(s.notionOperations(operations, account: read) == ["schema","query"])
        #expect(p.notionOperations(operations, account: insert) == ["page","blocks","append","createpage"])
        #expect(s.notionOperations(operations, account: insert) == ["schema","query","createrecord"])
        #expect(p.notionOperations(operations, account: update) == ["page","blocks","editblock"])
        #expect(s.notionOperations(operations, account: update) == ["schema","query","editproperty"])
        #expect(p.notionOperations(operations, account: full).count == 5)
        #expect(s.notionOperations(operations, account: full).count == 4)
        #expect(p.notionOperations(operations, account: nil).isEmpty)
        for key in ["installation","entry","id","declaration","origin","method"] {
            #expect(p.notionOperations(operations, account: full.updating(key,.string("other"))).isEmpty)
        }
        let altered = [operation("editblock","read"), operation("append","create"), operation("delete","update"),
            operation("page","read").updating("availability", .array([.string("widget")])),
            operation("blocks","read").updating("effects", .array([.string("read")])),
            operation("page","read").updating("connection", .string("other"))]
        #expect(p.notionOperations(altered, account: full).isEmpty)
    }

    @Test func nativeLabelsIdentifyTheAccountAndTarget() async throws {
        let row = account(["content.read"])
        let catalog = ComponentJSON.object(["installations": .array([]), "connections": .array([row]), "revision": .number(1)])
        let client = ComponentClient(area: UUID()) { payload in
            #expect(payload["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh()
        let label = client.bindingSource(binding(source).value)
        #expect(label.contains("Studio") && !label.contains("grant") && label.contains(item))
        #expect(!label.contains(" · "))
        let duplicate = row.updating("id", .string("other"))
        let peers = [row, duplicate]
        #expect(client.sourceAccountTitle(row, in: peers) == "Studio (grant)")
        #expect(client.sourceAccountTitle(duplicate, in: peers) == "Studio (other)")
        #expect(label != client.bindingSource(binding(page).value))
        let suite = "aides.notion." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        DesktopLocalization.$shared.withValue(local) {
            local.language = .simplifiedChinese
            #expect(client.bindingSource(binding(source).value).contains("数据源"))
            for op in operations {
                #expect(NotionTarget.permissionLabel(op).first?.isASCII == false)
            }
        }
    }
}

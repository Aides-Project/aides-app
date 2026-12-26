import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct MastoTileAccessTests {
    @Test func onlyCurrentLocalViewCanUpdateTheWidget() async throws {
        func id() -> ComponentJSON { .string(UUID().uuidString) }
        let area = UUID(), workspace = id(), installation = id(), connection = id(), connector = id()
        let resource = "mastodon.example.org.17"
        let provider = ComponentJSON.string("mastodon")
        let operation: ComponentJSON = .object([
            "id": .string("bookmarks"), "connection": provider, "availability": .array([.string("view")]),
            "resources": .array([.string("resource")]),
            "execution": .object(["adapter": .string("host"), "version": .number(1), "action": .string("read"),
                                  "capability": .string("service"), "profile": .object(["id": provider])])
        ])
        let definition: ComponentJSON = .object([
            "connections": .array([.object(["id": provider, "origin": .string(MastodonSignIn.origin)])]),
            "operations": .array([operation, operation.updating("id", .string("preview"))]),
            "purposeUses": .object(["bookmarks": .array([.string("display")]), "preview": .array([.string("display")])])
        ])
        let package: ComponentJSON = .object([
            "memberAreas": .array([.string(area.uuidString)]),
            "id": installation, "generation": id(), "connectors": .object(["mastodon": definition]),
            "manifest": .object(["id": provider, "widgets": .array([
                .object(["id": provider, "requires": .array([.string("connector:mastodon")])])])])
        ])
        let account: ComponentJSON = .object([
            "id": connection, "installation": installation, "entry": provider, "declaration": provider,
            "origin": .string(MastodonSignIn.origin), "method": .string("oauth"),
            "scopes": .array([.string("profile"), .string("bookmarks")]),
            "serviceOperations": .array([.string("bookmarks"), .string("preview")])
        ])
        func binding(_ kind: String) -> ComponentJSON {
            .object(["id": id(), "kind": .string(kind), "entry": provider, "enabled": .bool(true),
                     "area": .string(area.uuidString), "installation": installation, "version": .number(1)])
        }
        let source = binding("connector").updating("id", connector).updating("connection", connection)
            .updating("operations", .array([.string("bookmarks"), .string("preview")])).updating("resources", .array([.string(resource)]))
        let widget = binding("widget").updating("connector", connector).updating("connectorVersion", .number(1))
        let view = binding("view").updating("connector", connector).updating("connectorVersion", .number(1))

        var catalog = ComponentJSON.null, attempted = [String]()
        let client = ComponentClient(area: area) { request in
            let name = request["action"]?.stringValue ?? "unknown"
            attempted.append(name)
            guard name == "catalog" else { throw CancellationError() }
            return catalog
        }
        func refresh(_ rows: [ComponentJSON], actor: ComponentJSON, revision: Int = 1) async {
            catalog = .object(["memberships": .bool(true), "areaEnabled": .bool(true),
                               "workspaceID": workspace, "revision": .number(Double(revision)),
                               "accountAccess": .object([account.fieldID: .object(["status": .string("active")])]),
                               "installations": .array([package]), "connections": .array([actor]), "bindings": .array(rows)])
            await client.refresh(force: true)
        }
        let valid = [widget, view, source]
        await refresh(valid, actor: account)
        let now = Date.now
        let keys = DraftMemoryKeys()
        let drafts = MastoDrafts(store: keys)
        let draft = MastoDraft(body: "Private test body", visibility: "private", language: "en",
                               warning: "Private warning", authorship: "self")
        var reads = 0
        func tile(online: Bool = true) -> MastoTileState? {
            client.mastoTileState(widget, online: online, now: now) {
                reads += 1
                return drafts.count(client: client, binding: widget)
            }
        }
        #expect(tile()?.bookmarks == .notChecked)
        #expect(tile()?.pending == 0)
        try drafts.save(draft, client: client, binding: view)
        keys.reads = []
        client.recordMastoBookmarks(view: widget, status: "ok", now: now)
        #expect(tile()?.bookmarks == .notChecked)
        client.recordMastoBookmarks(view: view, status: "empty", now: now)
        let snapshot = try #require(tile())
        #expect(snapshot.bookmarks == .checked(.init("ok", at: now)))
        #expect(snapshot.pending == 1)
        #expect(!String(reflecting: snapshot).contains("Private"))
        #expect(keys.reads.allSatisfy { !$0.contains(".") })
        keys.locked = true
        #expect(tile()?.pending == nil)
        keys.locked = false
        client.recordMastoBookmarks(view: view, status: "stale", now: now)
        #expect(tile()?.bookmarks == .checked(.init("stale", at: now)))
        client.recordMastoBookmarks(view: view, status: "offline", now: now)
        #expect(tile()?.bookmarks == .checked(.init("offline", at: now)))
        let other = source.updating("resources", .array([.string("mastodon.other.example.org.17")]))
        await refresh([widget, view, other], actor: account)
        #expect(tile()?.bookmarks == .notChecked)
        #expect(tile()?.pending == 0)
        await refresh(valid, actor: account)
        let previousReads = reads
        #expect(tile(online: false) == nil)
        for rows in [
            [widget, source], valid + [view.updating("id", id())],
            [widget, view.updating("connector", id()), source],
            [widget, view, source.updating("version", .number(2))],
            [widget, view, source.updating("connection", id())],
            [widget, view, source.updating("resourcePurposes", .object([:]))],
            [widget, view, source.updating("dataPurposes", .array([]))],
            [widget, view, source.updating("enabled", .bool(false))],
            [widget.updating("widgetLayout", .object(["hidden": .bool(true)])), view, source]
        ] {
            await refresh(rows, actor: account)
            #expect(tile() == nil)
        }
        await refresh(valid, actor: account.updating("serviceOperations", .array([.string("bookmarks")])))
        #expect(tile()?.pending == nil)
        #expect(reads == previousReads)
        await refresh(valid, actor: account.updating("serviceOperations", .array([.string("preview")])))
        #expect(tile()?.bookmarks == .notAllowed)
        client.pruneMastoBookmarks(now: now)
        #expect(client.mastoBookmarks.isEmpty)
        client.recordMastoBookmarks(view: view, status: "ok", now: now)
        await refresh(valid, actor: account, revision: 2)
        #expect(tile()?.bookmarks == .notChecked)
        client.recordMastoBookmarks(view: view, status: "ok", now: now)
        client.invalidate()
        #expect(client.mastoBookmarks.isEmpty)
        #expect(tile() == nil)
        #expect(attempted.allSatisfy { $0 == "catalog" })
    }
}

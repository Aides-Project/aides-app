import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct MastoDraftsTests {
    private typealias JSON = ComponentJSON
    private let area = UUID(), workspace = UUID(), installation = UUID(), generation = UUID(), source = UUID()
    private let viewID = UUID(), widgetID = UUID(), account = UUID()
    private let draft = MastoDraft(body:"Local only",visibility:"private",language:"en",warning:"",authorship:"assisted")

    private func binding(_ kind: String, _ id: UUID) -> JSON {
        .object(["id":.string(id.uuidString),"entry":.string("mastodon"),"kind":.string(kind),
                 "area":.string(area.uuidString),"installation":.string(installation.uuidString),
                 "enabled":.bool(true),"version":.number(1)])
    }
    private var view: JSON { binding("view",viewID).updating("connector",.string(source.uuidString))
        .updating("connectorVersion",.number(1)) }
    private var widget: JSON { binding("widget",widgetID).updating("connector",.string(source.uuidString))
        .updating("connectorVersion",.number(1)) }
    private var connector: JSON { binding("connector",source).updating("connection",.string(account.uuidString))
        .updating("resources",.array([.string("mastodon.example.org.42")]))
        .updating("operations",.array([.string("preview")])) }
    private var actor: JSON {
        .object(["id":.string(account.uuidString),"entry":.string("mastodon"),"declaration":.string("mastodon"),
                 "origin":.string(MastodonSignIn.origin),"method":.string("oauth"),"name":.string("Same name"),
                 "installation":.string(installation.uuidString),"scopes":.array([.string("profile")]),
                 "serviceOperations":.array([.string("preview")])])
    }
    private var item: JSON {
        let operation: JSON = .object([
            "id":.string("preview"),"connection":.string("mastodon"),"availability":.array([.string("view")]),
            "resources":.array([.string("resource")]),
            "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                                 "action":.string("read"),"profile":.object(["id":.string("mastodon")])])])
        let definition: JSON = .object([
            "connections":.array([.object(["id":.string("mastodon"),"origin":.string(MastodonSignIn.origin)])]),
            "operations":.array([operation]),"purposeUses":.object(["preview":.array([.string("display")])])])
        return .object(["id":.string(installation.uuidString),"generation":.string(generation.uuidString),
                        "memberAreas":.array([.string(area.uuidString)]),"connectors":.object(["mastodon":definition]),
                        "manifest":.object(["id":.string("mastodon"),"widgets":.array([.object([
                            "id":.string("mastodon"),"requires":.array([.string("connector:mastodon")])])])])])
    }

    private func catalog(_ rows: [JSON]? = nil, _ revision: Int = 1) -> JSON {
        .object(["revision":.number(Double(revision)),"workspaceID":.string(workspace.uuidString),
                 "memberships":.bool(true),"areaEnabled":.bool(true),"bindings":.array(rows ?? [view,widget,connector]),
                 "accountAccess":.object([account.uuidString:.object(["status":.string("active")])]),
                 "unavailablePages":.array([]),"installations":.array([item]),"connections":.array([actor])])
    }

    private func open(_ snapshot: JSON) async -> ComponentClient {
        let client = ComponentClient(area:area) { request in
            #expect(request["action"] == .string("catalog"))
            return snapshot
        }
        await client.refresh(force:true)
        return client
    }

    @Test func restoreAfterRestartOnlyOnCurrentViewAndCountWithoutReadingContent() async throws {
        let keys = DraftMemoryKeys(), first = await open(catalog())
        let store = MastoDrafts(store:keys)
        store.reconcile(client:first)
        #expect(store.count(client:first,binding:widget) == 0)
        try store.save(draft,client:first,binding:view)
        for name in Array(keys.rows.keys) + keys.rows.values.flatMap({ $0.keys }) {
            #expect(!name.contains("example.org") && !name.contains("Same name") && !name.contains(draft.body))
        }
        first.invalidate()
        store.reconcile(client:first)
        #expect(store.count(client:first,binding:widget) == nil)
        let reopened = MastoDrafts(store:keys), client = await open(catalog(nil,9))
        reopened.reconcile(client:client)
        keys.reads = []
        #expect(reopened.count(client:client,binding:widget) == 1)
        #expect(keys.reads.count == 1)
        #expect(throws:MastoDraftError.denied) { _ = try reopened.load(client:client,binding:widget) }
        #expect(throws:MastoDraftError.denied) { try reopened.save(draft,client:client,binding:widget) }
        #expect(try reopened.load(client:client,binding:view) == draft)
        #expect(reopened.count(client:client,binding:widget.updating("version",.number(2))) == nil)
        let another = await open(catalog().updating("workspaceID",.string(UUID().uuidString)))
        reopened.reconcile(client:another)
        #expect(try reopened.load(client:another,binding:view) == nil)
        #expect(try reopened.load(client:client,binding:view) == draft)
        var updated = draft
        updated.body = "Edited"
        try reopened.save(updated,client:client,binding:view)
        try reopened.discard(ifMatching:draft,client:client,binding:view)
        #expect(try reopened.load(client:client,binding:view) == updated)
        try reopened.discard(client:client,binding:view)
        #expect(reopened.count(client:client,binding:widget) == 0)
    }

    @Test func instanceAndAccountSwitchAndDisabledGrantRetireExactlyOneSlot() async throws {
        let keys = DraftMemoryKeys(), store = MastoDrafts(store:keys)
        let replacement = UUID().uuidString
        let second = connector.updating("id",.string(UUID().uuidString)).updating("connection",.string(replacement))
        let otherView = view.updating("id",.string(UUID().uuidString)).updating("connector",second["id"])
        func snapshot(_ primary: JSON, revision: Int) -> JSON {
            catalog([primary,view,widget,second,otherView],revision)
                .updating("connections",.array([actor,actor.updating("id",.string(replacement))]))
                .updating("accountAccess",.object([account.uuidString:.object(["status":.string("active")]),
                                               replacement:.object(["status":.string("active")])]))
        }
        let first = await open(snapshot(connector,revision:1))
        try store.save(draft,client:first,binding:view)
        try store.save(draft,client:first,binding:otherView)
        let moved = connector.updating("resources",.array([.string("mastodon.other.example.org.42")]))
        let next = await open(snapshot(moved,revision:2))
        #expect(try store.load(client:next,binding:view) == nil)
        store.reconcile(client:next)
        #expect(throws:MastoDraftError.denied) { _ = try store.load(client:first,binding:view) }
        try store.save(draft,client:next,binding:view)
        store.reconcile(client:first)
        #expect(try store.load(client:next,binding:view) == draft)
        let revoked = await open(snapshot(moved.updating("enabled",.bool(false)),revision:3))
        store.reconcile(client:revoked)
        #expect(store.count(client:revoked,binding:widget) == nil)
        #expect(try store.load(client:revoked,binding:otherView) == draft)
        let back = await open(snapshot(connector,revision:4))
        #expect(try store.load(client:back,binding:view) == nil)
        try store.discard(client:back,binding:otherView)
        #expect(keys.rows.values.allSatisfy { $0.isEmpty })
    }

    @Test func partialCatalogRetainsDraftButLostPermissionOrReplacedGenerationPurgesIt() async throws {
        let inactive = JSON.object([account.uuidString:.object(["status":.string("paused")])])
        let denied = connector.updating("resourcePurposes",.object([:]))
        for snapshot in [
            catalog().updating("accountAccess",inactive),
            catalog().updating("areaEnabled",.bool(false)),
            catalog().updating("installations",.array([item.updating("generation",.string(UUID().uuidString))])),
            catalog().updating("connections",.array([actor.updating("serviceOperations",.array([]))])),
            catalog([denied,view,widget]),
            catalog([connector.updating("version",.number(2)),view,widget]),
            catalog([])
        ] {
            let keys = DraftMemoryKeys(), store = MastoDrafts(store:keys)
            let initial = await open(catalog())
            try store.save(draft,client:initial,binding:view)
            let partial = await open(catalog([]).updating("connections",nil))
            store.reconcile(client:partial)
            #expect(try store.load(client:initial,binding:view) == draft)
            let changed = await open(snapshot.updating("revision",.number(2)))
            store.reconcile(client:changed)
            #expect(keys.rows.values.allSatisfy { $0.isEmpty })
            #expect(store.count(client:initial,binding:widget) == nil)
        }
    }

    @Test func revokeWhileLockedCannotResurrectDraftWhenReenabled() async throws {
        let keys = DraftMemoryKeys(), store = MastoDrafts(store:keys)
        let initial = await open(catalog())
        try store.save(draft,client:initial,binding:view)
        keys.locked = true
        store.reconcile(client:await open(catalog([],2)))
        let restored = await open(catalog(nil,3))
        store.reconcile(client:restored)
        #expect(store.count(client:restored,binding:widget) == nil)
        keys.locked = false
        let before = keys.rows
        #expect(store.count(client:restored,binding:widget) == nil)
        #expect(keys.rows == before)
        #expect(try store.load(client:restored,binding:view) == nil)
        #expect(keys.rows.values.allSatisfy { $0.isEmpty })
    }
}

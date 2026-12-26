import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentRSSBindingTests {
    private final class Catalog { var value: ComponentJSON = .null }
    let feed = "https://news.test/feed.xml?lang=en"

    @Test func onlyExplicitSinglePublicFeedCanSave() {
        let example = ComponentJSON.object(["resources":.array([.string(feed)]),"eligible":.bool(true),
            "operations":.array([.string("timeline"),.string("extract")])])
        var draft = BindingDraft(existing:example)
        draft.selectRSS(feed)
        #expect(draft.value.flag("eligible"))
        #expect(RSSBinding.source(draft.value) == feed)
        for bad in ["http://news.test/feed","https://127.0.0.1/article","https://a.local/feed",
                    "https://a.test:8080/feed","https://a.test?q=word","https://a.test?token=value",
                    "https://a.test?id=a&id=b","https://user@news.test/feed","https://news.test/feed#private",
                    "https://news.test/feed\nhttps://next.test/feed",""] {
            draft.selectRSS(bad)
            #expect(RSSBinding.source(draft.value) == nil)
        }
        draft.selectRSS("https://news.test:443/feed?channel_id=docs-1")
        #expect(RSSBinding.source(draft.value) != nil)
        #expect(!draft.value.flag("eligible"))
        #expect(draft.value.items("operations").isEmpty)
        #expect(RSSBinding.source(draft.value.updating("resources",.array([.string(feed),.string(feed)]))) == nil)
    }

    @Test func installationAndFeedArePinnedAcrossUnsubscribeConfirmation() async throws {
        let area = UUID()
        let definition = ComponentJSON.object(["operations":.array([.object(["id":.string("cached"),
            "execution":.object(["adapter":.string("host"),"version":.number(1),"profile":.object(["id":.string("rss")]),
                "action":.string("read"),"capability":.string("service")])])])])
        #expect(RSSBinding.matches(definition))
        #expect(!RSSBinding.matches(.object(["id":.string("rss")])))
        let link = ComponentJSON.object(["area":.string(area.uuidString),"installation":.string("instance"),
            "kind":.string("connector"),"entry":.string("source"),"version":.number(7),"id":.string("link"),
            "operations":.array([.string("delete-feed"),.string("delete-mark")]),"enabled":.bool(true),
            "slots":.object(["reading":.object(["dataset":.string("d"),"permissions":.array([.string("manage")])])]),
            "resources":.array([.string(feed)])])
        let item = ComponentJSON.object(["id":.string("instance"),"generation":.string("current"),
            "connectors":.object(["source":definition])])
        let data = ComponentJSON.object(["area":.string(area.uuidString),"id":.string("d"),
            "manager":.string("instance"),"revision":.number(12)])
        let catalog = ComponentJSON.object(["workspaceID":.string("workspace"),"revision":.number(5),
            "installations":.array([item]),"bindings":.array([link]),"datasets":.array([data])])
        let fresh = Catalog()
        fresh.value = catalog
        var calls = [ComponentJSON]()
        let client = ComponentClient(area:area) { request in
            if request["action"] == .string("catalog") { return fresh.value }
            calls.append(.object(request))
            return .object([:])
        }
        await client.refresh(force:true)
        #expect(client.bindingSource(link) == feed)
        let chosen = try #require(RSSRemoval(client:client,connector:link))
        try await chosen.commit(client,delete:false)
        #expect(calls.first?["action"] == .string("removeRSS"))
        #expect(calls.first?["erase"] == nil)
        #expect(calls.first?["source"] == .string(feed))
        #expect(calls.first?["version"] == .number(7))
        try await chosen.commit(client,delete:true)
        #expect(calls.last?["erase"]?["revision"] == .number(12))
        #expect(calls.last?["erase"]?["confirmed"] == .bool(true))
        // Even when revision numbers coincide, a stale destructive prompt
        // must not follow a host change or a newly shared dataset.
        fresh.value = catalog.updating("workspaceID", .string("different"))
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await chosen.commit(client, delete: false) }
        fresh.value = catalog.updating("bindings", .array([link, link.updating("id", .string("other"))]))
        await client.refresh(force: true)
        await #expect(throws: (any Error).self) { try await chosen.commit(client, delete: true) }
        #expect(calls.count == 2)
        fresh.value = catalog.updating("bindings",.array([link,link.updating("id",.string("duplicate"))]))
            .updating("revision",.number(6))
        await client.refresh(force:true)
        #expect(RSSRemoval(client:client,connector:link)?.erase == nil)
        await #expect(throws:(any Error).self) { try await chosen.commit(client,delete:true) }
        #expect(calls.count == 2)
    }
}

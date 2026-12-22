import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentInboxTests {
    private func json(_ text:String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(text.utf8))
    }

    @Test func onlyCurrentHumanReadGrantsGroupAndEachRequestKeepsItsBinding() async throws {
        let area = UUID()
        let package = try json(#"""
        {"id":"installed","presentations":{"view.reader":4},
         "manifest":{"views":[{"id":"reader","requires":["connector:reader"]}]},
         "connectors":{"reader":{"operations":[{"id":"folders","connection":"service1","availability":["view"],
         "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"service1"}}},
         {"id":"inbox","connection":"service1","availability":["view"],
         "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"service1"}},
         "output":{"properties":{"items":{"items":{"required":["id","version","account","subject","sender","date","folder","unread","starred"]}}}}}]}}}
        """#)
        let page = try json(#"""
        {"id":"one","kind":"view","entry":"reader","installation":"installed","enabled":true,
         "version":3,"connector":"first","connectorVersion":2}
        """#).updating("area",.string(area.uuidString))
        let connector = try json(#"""
        {"id":"first","kind":"connector","entry":"reader","installation":"installed","enabled":true,
         "version":2,"connection":"a","operations":["inbox","folders"]}
        """#).updating("area",.string(area.uuidString))
        let account = try json(#"""
        {"id":"a","installation":"installed","entry":"reader","declaration":"service1","name":"Studio","scopes":["mail.list"]}
        """#)
        let other = page.updating("id",.string("two")).updating("version",.number(5)).updating("connector",.string("second"))
        let next = connector.updating("id",.string("second")).updating("connection",.string("b"))
        let second = account.updating("id",.string("b"))
        let identical = try json(#"{"items":[{"id":"same","version":"v","thread":"reused","account":"untrusted"}]}"#)
        var catalog = ComponentJSON.object([:])
        var sent: [ComponentClient.Payload] = []
        let client = ComponentClient(area:area) { body in
            if body["action"] == .string("catalog") { return catalog }
            sent.append(body)
            return identical
        }
        func load(_ view:ComponentJSON, _ link:ComponentJSON, _ principal:ComponentJSON,
                  _ install:ComponentJSON, enabled:Bool = true) async -> [InboxAccount] {
            catalog = .object(["revision":.number(1),"areaEnabled":.bool(enabled),"installations":.array([install]),
                "connections":.array([account,principal]),"bindings":.array([page,connector,view,link])])
            await client.refresh(force:true)
            return client.inboxAccounts(for:page)
        }
        for invalid in [other.updating("projects",.array([.string("other")])),other.updating("enabled",.bool(false)),
                        other.updating("installation",.string("fork")),other.updating("connectorVersion",.number(1)),
                        other.updating("area",.string(UUID().uuidString)),other.updating("connector",.string("first"))] {
            #expect(await load(invalid,next,second,package).map(\.id) == ["one"])
        }
        for invalid in [next.updating("enabled",.bool(false)),next.updating("operations",.array([.string("find")])),
                        next.updating("connection",.string("a")),next.updating("version",.number(4))] {
            #expect(await load(other,invalid,second,package).count == 1)
        }
        #expect(await load(other,next,second.updating("scopes",.array([.string("mail.agent")])),package).count == 1)
        #expect(await load(other,next,second,package,enabled:false).isEmpty)
        let agent = try json(package.prettyJSON.replacingOccurrences(of:"\"view\"",with:"\"agent\""))
        #expect(await load(other,next,second,agent).isEmpty)
        let group = await load(other,next,second,package)
        #expect(group.map(\.id) == ["one","two"])
        #expect(sent.isEmpty)
        var labels: [String] = []
        for item in group {
            let response = try await client.pageRequest("invoke",binding:item.binding,
                fields:["operation":.string("inbox"),"source":.string("inbox"),"readOnly":.bool(true)])
            let row = try #require(item.labeled(response)?.items("items").first)
            labels.append(row.text("account"))
            #expect(row.text("thread") == "reused")
        }
        #expect(labels == ["Studio · first","Studio · second"])
        #expect(sent.map { $0["binding"] } == [.string("one"),.string("two")])
        #expect(sent.map { $0["version"] } == [.number(3),.number(5)])
        #expect(sent.allSatisfy { $0["area"] == .string(area.uuidString) && $0["account"] == nil })
        _ = await load(other,next.updating("enabled",.bool(false)),second,package)
        await #expect(throws: ComponentPagePresentation.ReviewRequired.self) {
            try await client.pageRequest("invoke",binding:other)
        }
        #expect(sent.count == 2)
    }
}

extension ComponentInboxTests {
    @Test func changingAnyFilterClearsOnlyItsOwnContinuation() throws {
        let current = try json(#"{"cursor":"opaque","folder":"inbox","destination":"keep"}"#)
        for name in InboxAccount.filters {
            let proposed = current.updating(name, name == "unread" ? .bool(true) : .string("changed"))
            let edited = InboxAccount.fields(proposed,after:current)
            #expect(edited.text("cursor").isEmpty)
            #expect(edited.text("destination") == "keep")
        }
        let paged = current.updating("cursor",.string("next"))
        #expect(InboxAccount.fields(paged,after:current) == paged)
        #expect(InboxAccount.fields(current.updating("filters",.bool(true)),after:current)["cursor"] == current["cursor"])
        #expect(InboxAccount.notice(for:try json(#"{"status":"restricted"}"#)) != nil)
        #expect(InboxAccount.notice(for:try json(#"{"status":"partial"}"#)) != nil)
        #expect(InboxAccount.notice(for:try json(#"{"status":"rateLimited"}"#)) != nil)
        #expect(InboxAccount.notice(for:try json(#"{"status":"empty"}"#)) == nil)
        let folder = try json(#"{"type":"picker","id":"folder"}"#)
        #expect(PageField.valid(folder,value:.string(""),choices:["other"]))
        #expect(!PageField.valid(folder.updating("required",.bool(true)),value:.string(""),choices:["other"]))
    }
}

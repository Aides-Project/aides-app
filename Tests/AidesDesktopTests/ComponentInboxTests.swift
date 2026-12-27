import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentInboxTests {
    private func json(_ text:String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(text.utf8))
    }

    @Test func aliasesDisambiguateOnlyWhenNeededAndPreserveProviderText() {
        let labels = MailAccountCaption.labels([
            ("a · b", "private"), ("Team", "12345678A"), ("team", "12345678B"), ("Team", "abcdefghij")
        ])
        #expect(labels == ["a · b", "Team (12345678A)", "team (12345678B)", "Team (abcdefgh)"])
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
         "version":2,"connection":"a","operations":["inbox","folders","open","folderrename","folderdelete","change","trash"]}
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
        #expect(group.allSatisfy { $0.operations == ["inbox","folders"] })
        #expect(sent.isEmpty)
        var labels: [String] = []
        for item in group {
            let response = try await client.pageRequest("invoke",binding:item.binding,
                fields:["operation":.string("inbox"),"source":.string("inbox"),"readOnly":.bool(true)])
            let row = try #require(item.labeled(response)?.items("items").first)
            labels.append(row.text("account"))
            #expect(row.text("thread") == "reused")
        }
        #expect(labels == ["Studio (first)","Studio (second)"])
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

extension ComponentInboxTests {
    @Test func reviewConsumesEachSelectionOnlyAfterVerificationAndNeverChangesTargets() throws {
        let epoch = UUID()
        let binding = try json(#"{"id":"v","version":2,"connectorVersion":7}"#)
        let account = InboxAccount(binding:binding,account:"a",label:"A",operations:["change"])
        let rows = try json(#"[{"id":"x","version":"v1"},{"id":"y","version":"v2"}]"#).arrayValue ?? []
        let read = try json(#"{"id":"read","operation":"change","input":{"id":"$row.id","version":"$row.version","change":"read"}}"#)
        let move = try json(#"{"id":"move","operation":"change","input":{"id":"$row.id","version":"$row.version","change":"move","destination":"$state.destination"}}"#)
        let trash = try json(#"{"id":"trash","operation":"trash","input":{"id":"$row.id","version":"$row.version"}}"#)
        let forged = read.updating("input",try json(#"{"id":"x","version":"v1","change":"read"}"#))
        let draft = InboxReview(epoch:epoch,account:account,rows:rows,actions:[read,move,trash,forged])
        var review = try #require(draft)
        #expect(review.actions == [read,move])
        #expect(InboxReview(epoch:epoch,account:account,rows:rows + rows,actions:[read]) == nil)
        review.selected = ["y","x","foreign"]
        review.prepare(trash,folders:[])
        review.destination = "foreign"
        review.prepare(move,folders:[])
        review.prepare(move,folders:[try json(#"{"id":"foreign","role":"trash"}"#)])
        #expect(review.action == nil)
        review.prepare(read,folders:[])
        #expect(review.targets == rows)
        #expect(review.take(epoch:UUID(),binding:binding) == nil)
        #expect(review.take(epoch:epoch,binding:binding.updating("id",.string("other"))) == nil)
        #expect(review.take(epoch:epoch,binding:binding.updating("connectorVersion",.number(8))) == nil)
        #expect(review.take(epoch:epoch,binding:binding) == rows.first)
        #expect(review.take(epoch:epoch,binding:binding) == nil)
        for status in ["denied","unknown","failed","waiting","ok","partial"] {
            var interrupted = review
            #expect(interrupted.acknowledge(.object(["status":.string(status)])) == false)
            #expect(interrupted.take(epoch:epoch,binding:binding) == nil)
            #expect(interrupted.verified == 0)
        }
        let receipt = try json(#"{"status":"verified"}"#)
        #expect(review.acknowledge(receipt) == true)
        #expect(review.acknowledge(receipt) == false)
        #expect(review.take(epoch:epoch,binding:binding) == rows.last)
        #expect(review.acknowledge(receipt) == true)
        #expect(review.take(epoch:epoch,binding:binding) == nil)
    }
}

extension ComponentInboxTests {
    @Test func nativeContinuationPreservesUnrelatedFieldsAndRetryDelay() throws {
        let controls = try json(#"""
        [{"id":"sender","type":"input"},{"type":"text"},{"type":"row","children":[{"type":"text","source":"inbox","fields":["next"]}]},
         {"type":"search","id":"cursor"},{"type":"row","children":[{"type":"text","source":"inbox","fields":["retryAfter"]}]},
         {"type":"toggle","id":"extra"}]
        """#).arrayValue ?? []
        let initial = InboxAccount.filterControls(controls,result:nil)
        #expect(initial.map(\.fieldID) == ["sender","extra"])
        let limited = InboxAccount.filterControls(controls,result:try json(#"{"status":"rateLimited","retryAfter":3}"#))
        #expect(limited == [controls[0],controls[4],controls[5]])
        let unrelated = Array(controls.dropFirst(2))
        #expect(InboxAccount.filterControls(unrelated,result:nil) == unrelated)
    }
}

extension ComponentInboxTests {
    @Test func batchMarkRequiresExactPickerAndUsesTheOriginalRowBoundOperation() throws {
        let binding = try json(#"{"id":"view","version":1}"#)
        let account = InboxAccount(binding:binding,account:"a",label:"A",operations:["change","trash"])
        let rows = try json(#"[{"id":"x","version":"1"},{"id":"y","version":"2"}]"#).arrayValue ?? []
        let mark = try json(#"""
        {"id":"mark","name":"@l10n:operation.mark","operation":"change",
         "input":{"id":"$row.id","version":"$row.version","change":"$state.marking"}}
        """#)
        let picker = try json(#"""
        {"type":"picker","id":"marking","title":"@l10n:field.marking","options":["read","unread","star","unstar"],
         "optionLabels":["@l10n:operation.read","@l10n:operation.unread","@l10n:operation.star","@l10n:operation.unstar"],"required":true}
        """#)
        let epoch = UUID()
        func batch(_ action:ComponentJSON, _ control:ComponentJSON) -> InboxReview? {
            InboxReview(epoch:epoch,account:account,rows:rows,actions:[action],controls:[control])
        }
        for invalid in [picker.updating("required",nil),picker.updating("optionLabels",nil),picker.updating("options",.array([]))] {
            #expect(batch(mark,invalid) == nil)
        }
        for invalid in [mark.updating("name",nil),mark.updating("operation",.string("delete")),
                        mark.updating("input",mark["input"]?.updating("version",.string("fixed")))] {
            #expect(batch(invalid,picker) == nil)
        }
        let draft = try #require(batch(mark,picker))
        let changes = ["read","unread","star","unstar"]
        #expect(draft.actions.map(\.fieldName) == changes.map { "@l10n:operation." + $0 })
        for (entry,change) in zip(draft.actions,changes) {
            var review = draft
            review.selected = ["x","y"]
            review.prepare(entry,folders:[])
            #expect(review.action?.fieldID == "mark")
            for row in rows {
                let target = review.take(epoch:epoch,binding:binding)
                let next = try #require(target)
                let state = review.fields(for:try json(#"{"marking":"","destination":"elsewhere"}"#))
                let parameters = try ComponentPage.parameters(mark,state:state,row:next)
                #expect(parameters == row.updating("change",.string(change)))
                #expect(review.take(epoch:epoch,binding:binding) == nil)
                #expect(review.acknowledge(.object(["status":.string("verified")])) == true)
            }
        }
        let legacy = changes.map { mark.updating("id",.string($0)).updating("input",mark["input"]?.updating("change",.string($0))) }
        #expect(InboxReview(epoch:epoch,account:account,rows:rows,actions:legacy)?.actions == legacy)
    }
}

extension ComponentInboxTests {
    @Test func exitingReviewDoesNotReopenOrChangeAnotherBatch() throws {
        let epoch = UUID()
        let account = InboxAccount(binding:.null,account:"a",label:"A",operations:["trash"])
        let row = try json(#"{"id":"m","version":"1"}"#)
        let action = try json(#"{"id":"trash","operation":"trash","input":{"id":"$row.id","version":"$row.version"}}"#)
        func start() throws -> InboxReview {
            try #require(InboxReview(epoch:epoch,account:account,rows:[row],actions:[action]))
        }
        let first = try start()
        var current: InboxReview? = first
        let menu = first.binding(in:Binding(get:{ current },set:{ current = $0 }))
        menu.wrappedValue.selected = ["m"]
        #expect(current?.selected == ["m"])
        current = nil
        _ = menu.wrappedValue
        menu.wrappedValue.selected = ["m"]
        #expect(current == nil)
        current = try start()
        menu.wrappedValue.selected = ["m"]
        #expect(current?.selected.isEmpty == true)
    }
}

import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct InboxSourcesTests {
    private func json(_ text:String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(text.utf8))
    }

    private let account = InboxAccount(binding:.null,account:"a",label:"A",
        operations:["inbox","folders","change","identities","localdrafts","filelist","attachmentsave"])

    @Test func onlyVisibleAuthorizedFixedReads() throws {
        let raw = try json(#"""
        {"title":"Writer","dataSources":[{"id":"localdrafts","operation":"localdrafts","input":{}},
            {"id":"identities","operation":"identities","input":{}},
            {"id":"filelist","operation":"filelist","input":{"resource":"attachments"}}],
         "layout":[{"type":"list","visibleWhen":"saved","source":"localdrafts"},
             {"type":"form","visibleWhen":"writing","children":[
                 {"type":"group","visibleWhen":"sending","children":[
                    {"type":"picker","source":"identities"},{"type":"list","source":"identities"}]},
                 {"type":"list","source":"filelist","visibleWhen":"files"}]}]}
        """#)
        let page = try ComponentPage(raw)
        let all = InboxSources(page:page,account:account)
        let hidden = try json(#"{"writing":false,"files":true,"sending":true,"body":"private"}"#)
        let open = hidden.updating("writing",.bool(true))
        #expect(all.visible(on:page,fields:hidden).isEmpty)
        #expect(all.visible(on:page,fields:hidden.updating("saved",.bool(true))) == ["localdrafts"])
        #expect(all.visible(on:page,fields:open) == ["filelist","identities"])
        #expect(all.visible(on:page,fields:open.updating("body",.string("edited"))) == ["filelist","identities"])
        #expect(all.directory?.fieldID == "filelist")
        let limited = InboxAccount(binding:.null,account:"b",label:"B",operations:["identities"])
        let plan = InboxSources(page:page,account:limited)
        #expect(plan.directory == nil)
        #expect(plan.visible(on:page,fields:open.updating("saved",.bool(true))) == ["identities"])
        let other = try json(#"""
        [{"id":"localdrafts","operation":"identities","input":{}},
         {"id":"identities","operation":"identities","input":{"value":"$state.body"}},
         {"id":"filelist","operation":"filelist","input":{"resource":"other"}}]
        """#)
        let forged = try ComponentPage(raw.updating("dataSources",other))
        #expect(InboxSources(page:forged,account:account).available.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_INBOX_ATTACHMENT_FIXTURES"] != nil))
    func allMailViewsInArchive() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_INBOX_ATTACHMENT_FIXTURES"]))
        let unpacked = try UnpackedComponentFixture(at: root)
        func read(_ file:String) throws -> ComponentJSON {
            try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:root.appending(path:file+".json")))
        }
        let tables = try ["en":read("locales/en"),"zh-Hans":read("locales/zh-Hans")]
        for profile in ["fastmail","gmail","outlook","imap","icloud","smtp","icloudsmtp"] {
            let page = try ComponentPage(read("views/"+profile),tables:tables)
            let smtp = ComponentMailProfile(rawValue:profile)?.sending == true
            let initial = try #require(page.content["state"])
            let plan = InboxSources(page:page,account:account)
            let base: Set<String> = smtp ? [] : ["inbox"]
            #expect(plan.available == Set(page.sources.map(\.fieldID)))
            #expect(plan.visible(on:page,fields:initial) == base)
            #expect(plan.visible(on:page,fields:initial.updating("saved",.bool(true))) == base.union(["localdrafts"]))
            #expect(plan.visible(on:page,fields:initial.updating("received",.bool(true))) == base)
            let writing = initial.updating("writing",.bool(true))
            #expect(plan.visible(on:page,fields:writing) == (smtp ? ["identities"] : base))
            let advanced = writing.updating("sending",.bool(true)).updating("files",.bool(true))
            #expect(plan.visible(on:page,fields:advanced) == plan.available.subtracting(["localdrafts","folders"]))
            #expect(plan.visible(on:page,fields:advanced.updating("writing",.bool(false))) == base)
            if !smtp {
                for key in ["filters","organize"] {
                    #expect(plan.visible(on:page,fields:initial.updating(key,.bool(true))) == ["inbox","folders"])
                }
                let row = try json(#"{"id":"m","version":"1"}"#)
                var review = try #require(InboxReview(epoch:UUID(),account:account,rows:[row],
                    actions:page.content.items("actions"),controls:page.controls))
                #expect(plan.visible(on:page,fields:advanced,review:review) == ["folders"])
                review.selected = ["m"]
                review.prepare(try #require(page.action("archive")),folders:[])
                #expect(plan.visible(on:page,fields:advanced,review:review).isEmpty)
            }
            let area = UUID()
            let install = UUID().uuidString
            let package = ComponentJSON.object(["id":.string(install),"manifest":try read("component"),
                "connectors":.object([profile:try unpacked.connector(profile)]),
                "presentations":.object(["view."+profile:.number(4)])])
            let view = try json(#"{"id":"v","kind":"view","enabled":true,"connector":"c","connectorVersion":1}"#)
                .updating("installation",.string(install)).updating("area",.string(area.uuidString)).updating("entry",.string(profile))
            let connector = try json(#"{"id":"c","kind":"connector","enabled":true,"version":1,"connection":"a"}"#)
                .updating("installation",.string(install)).updating("area",view["area"]).updating("entry",.string(profile))
                .updating("operations",.array(account.operations.map(ComponentJSON.string)))
            let connection = try json(#"{"id":"a","scopes":["mail.draft"]}"#)
                .updating("entry",.string(profile)).updating("declaration",.string(profile))
                .updating("installation",.string(install))
                .updating("method",.string("appPassword"))
                .updating("origin",ComponentMailProfile(rawValue:profile).map { .string($0.origin) })
            let client = ComponentClient(area:area) { _ in
                .object(["revision":.number(1),"installations":.array([package]),"bindings":.array([view,connector]),
                         "connections":.array([connection])])
            }
            await client.refresh()
            let writer = try #require(client.standaloneWriter(page,binding:view))
            #expect(InboxSources(page:page,account:writer).available == ["localdrafts"])
        }
    }
}

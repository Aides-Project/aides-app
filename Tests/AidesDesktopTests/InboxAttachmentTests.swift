import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct InboxAttachmentTests {
    private let epoch = UUID()
    private let binding = ComponentJSON.object(["id":.string("alpha"),"connectorVersion":.number(6)])
    private let row = ComponentJSON.object(["id":.string("message"),"version":.string("v1")])
    private let digest = String(repeating:"a",count:64)

    private func part(_ id:String) -> ComponentJSON {
        .object(["attachment":.string(id),"name":.string("invoice.txt"),"size":.number(24),"digest":.string(digest)])
    }
    private func list(_ parts:[ComponentJSON]) throws -> InboxAttachments {
        try InboxAttachments(output:.object(["items":.array(parts),"status":.string(parts.isEmpty ? "empty":"ok")]),
                             row:row,binding:binding,epoch:epoch)
    }

    @Test func scopedPerListingEvenForIdenticalNames() throws {
        let parts = [part("first"),part("second")]
        let items = try list(parts)
        let selected = ComponentJSON.object(["incoming":.string(items.choices[1].id)])
        #expect(items.selected(.object(["incoming":.string("second")]),row:row) == nil)
        #expect(items.selected(selected,row:row,now:items.expiry) == nil)
        #expect(try list(parts).selected(selected,row:row) == nil)
        #expect(try list([]).choices.isEmpty)
        #expect(throws:ServerError.self) { try list(parts + parts) }
        for name in ["../a","x\\a","a\nb","a\u{202e}b",""] {
            #expect(throws:ServerError.self) { try list([part("a").updating("name",.string(name))]) }
        }
        let input = row.updating("attachment",selected["incoming"]).updating("page",.number(1))
        func request(_ input:ComponentJSON, _ target:ComponentJSON, _ view:ComponentJSON, _ grant:UUID) throws -> ComponentJSON {
            try items.request(input,for:.preview,fields:selected,row:target,binding:view,epoch:grant)
        }
        #expect(try request(input,row,binding,epoch)["attachment"] == .string("second"))
        for invalid in [input.updating("page",.number(0)), input.updating("attachment",.string("second")),
                        input.updating("version",.string("v2"))] {
            #expect(throws:ComponentPage.Invalid.self) { try request(invalid,row,binding,epoch) }
        }
        #expect(throws:ComponentPage.Invalid.self) { try request(input,row,binding,UUID()) }
        #expect(throws:ComponentPage.Invalid.self) { try request(input,row.updating("id",.string("other")),binding,epoch) }
        #expect(throws:ComponentPage.Invalid.self) { try request(input,row,binding.updating("connectorVersion",.number(7)),epoch) }
        #expect(throws:ComponentPage.Invalid.self) { try request(input,row,binding.updating("id",.string("beta")),epoch) }
    }

    @Test func requiresHumanServiceScopeAndOutputCreateGrant() throws {
        let operations = Set(InboxAttachmentAction.allCases.map(\.rawValue))
        #expect(InboxAccount.authorized(operations,scopes:["mail.list","mail.body","mail.agent"]).isEmpty)
        #expect(InboxAccount.authorized(operations,scopes:["mail.attachment"]) == operations)
        let read = ComponentJSON.object(["adapter":.string("host"),"version":.number(1),"action":.string("read"),
                                         "capability":.string("service"),"profile":.object(["id":.string("gmail")])])
        let op = ComponentJSON.object(["id":.string("attachmentpreview"),"connection":.string("gmail"),"execution":read,
            "output":.object(["properties":.object(["preview":.object(["type":.string("object")])])]),
            "availability":.array([.string("view")])])
        let preview = InboxAttachmentAction.preview
        #expect(preview.accepts(op,profile:"gmail"))
        #expect(!preview.accepts(op,profile:"gmailagent"))
        for invalid in [op.updating("output",nil),op.updating("id",.string("attachments")),
                        op.updating("execution",read.updating("action",.string("create"))),
                        op.updating("availability",.array([.string("view"),.string("agent")]))] {
            #expect(!preview.accepts(invalid,profile:"gmail"))
        }
        let output = ComponentJSON.object(["resource":.string("attachments"),"actions":.array([.string("create")])])
        func allows(_ key:String, _ grant:ComponentJSON) -> Bool {
            InboxAttachmentAction.hasOutput(.object(["fileSelections":.object([key:grant])]))
        }
        #expect(allows("output",output))
        #expect(!allows("source",output))
        #expect(!allows("output",output.updating("actions",.array([.string("read")]))))
        #expect(!allows("output",output.updating("resource",.string("other"))))
    }

    @Test func previewsAreInlineOnlyAndReceiptsRetainOnlyMatchedVisibleFields() throws {
        let selected = try list([part("opaque")]).choices[0]
        let output = part("opaque").updating("kind",.string("staged")).updating("mediaType",.string("text/plain"))
            .updating("preview",.object(["type":.string("text"),"text":.string("untrusted")]))
        guard case .text("untrusted") = try selected.preview(output,epoch:epoch).content else {
            Issue.record("Expected an inline text preview"); return
        }
        for invalid in [output.updating("transfer",.string("x")),output.updating("handle",.string("x")),
                        output.updating("size",.number(2)),output.updating("name",.string("other"))] {
            #expect(throws:ServerError.self) { try selected.preview(invalid,epoch:epoch) }
        }
        let item = part("opaque").updating("index",.number(0)).updating("status",.string("ok"))
        func check(_ items:[ComponentJSON]) throws -> ComponentJSON {
            try selected.receipt(.object(["receipt":.string("hidden"),"items":.array(items)]))
        }
        let result = try check([item])
        #expect(!result.flag("partial"))
        #expect(!result.prettyJSON.contains("opaque") && !result.prettyJSON.contains("hidden"))
        for status in ["pending","unknown","failed","ok\n","success","verified"] {
            #expect(try check([item.updating("status",.string(status))]).flag("partial"))
        }
        for invalid in [[],[item,item],[item.updating("digest",.string("different"))],[item.updating("name",.string("other"))]] {
            #expect(throws:ServerError.self) { try check(invalid) }
        }
    }

    /// Directory contains an unpacked test ZIP and scrubbed synthetic
    /// host outputs (one mailattach-<profile>.json per service).
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_INBOX_ATTACHMENT_FIXTURES"] != nil))
    func archiveAndHostOutputs() throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_INBOX_ATTACHMENT_FIXTURES"]))
        let unpacked = try UnpackedComponentFixture(at: root)
        func read(_ file:String) throws -> ComponentJSON {
            try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:root.appending(path:file+".json")))
        }
        let locales = try ["en":read("locales/en"),"zh-Hans":read("locales/zh-Hans")]
        for profile in ["fastmail","outlook","icloud","imap","gmail"] {
            let connector = try unpacked.connector(profile)
            let output = try read("mailattach-" + profile)
            let parts = try InboxAttachments(output:output["attachments"] ?? .null,row:row,binding:binding,epoch:epoch)
            let choice = try #require(parts.choices.first)
            for language in locales.keys {
                let page = try ComponentPage(read("views/" + profile),tables:locales,preferences:[language])
                #expect(InboxAccount.accepts(page))
                let account = InboxAccount(binding:binding,account:"a",label:"Test",operations:["change","trash"])
                let batch = try #require(InboxReview(epoch:epoch,account:account,rows:[row],
                    actions:page.content.items("actions"),controls:page.controls))
                #expect(batch.actions.map(\.fieldID) == ["mark","mark","mark","mark","archive","restore","move","trash"])
                #expect(batch.actions.allSatisfy { !page.localize($0.fieldName).contains("@l10n:") })
                let legacy = ["read","unread","star","unstar"].map { id in
                    ComponentJSON.object(["id":.string(id),"operation":.string("change"),
                        "input":.object(["id":.string("$row.id"),"version":.string("$row.version"),"change":.string(id)])])
                } + Array(batch.actions.dropFirst(4))
                #expect(InboxReview(epoch:epoch,account:account,rows:[row],actions:legacy)?.actions == legacy)
                var form = ComponentActionForm()
                form.fields = (page.content["state"] ?? .null).updating("incoming",.string(choice.id))
                let directory = ComponentJSON.string(String(repeating:"d",count:64))
                for route in InboxAttachmentAction.allCases {
                    let action = try #require(page.action(route.rawValue))
                    let op = try #require(connector.items("operations").first { $0.fieldID == route.rawValue })
                    #expect(route.matches(action) && route.accepts(op,profile:profile))
                    #expect(page.resultNode(for:route.rawValue) != nil)
                    if route == .save { #expect(!ComponentActionForm.ready(action,result:nil,data:[:])) }
                    let input = try form.begin(action,row:row,data:["filelist":.object(["directory":directory])],page:page)
                    if route == .list { #expect(input == row); continue }
                    let request = try parts.request(input,for:route,fields:form.fields,row:row,binding:binding,epoch:epoch)
                    #expect(request["attachment"] == output["attachments"]?.items("items").first?["attachment"])
                    if route == .save {
                        #expect(request["directory"] == directory)
                        #expect(try !choice.receipt(output[route.rawValue] ?? .null).flag("partial"))
                    } else {
                        #expect(request["page"] == .number(1))
                        #expect(try choice.preview(output[route.rawValue] ?? .null,epoch:epoch).name == choice.name)
                    }
                }
            }
        }
    }
}

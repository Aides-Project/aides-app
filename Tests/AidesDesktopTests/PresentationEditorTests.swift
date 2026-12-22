import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct PresentationEditorTests {
    func json(_ text: String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self, from: Data(text.utf8))
    }

    func page() throws -> ComponentJSON {
        try json(#"""
        {"presentationVersion":4,"title":"Editor",
         "navigation":{"editor":{"form":"entry","show":"visible","fields":["owner","body","tokens","source"],
             "fill":["copy","edit"],"reset":["choice","names"],
             "version":{"action":"store","open":"edit","fields":["local","revision"]},
             "append":{"action":"append","field":"token","label":"name","target":"tokens","labels":"names"},
             "select":{"id":"choice","source":"owners","key":"key","field":"value","target":"owner"}}},
         "state":{"visible":false,"owner":"","body":"","tokens":"","source":"","choice":"","names":"","local":"","revision":"","other":"keep"},
         "dataSources":[{"id":"owners","operation":"owners"}],
         "actions":[{"id":"copy","operation":"template"},{"id":"edit","operation":"open"},
                    {"id":"store","operation":"write"},{"id":"append","operation":"add"}],
         "layout":[{"type":"toggle","id":"visible","title":"Visible"},
                   {"type":"form","id":"entry","visibleWhen":"visible","children":[
                      {"type":"picker","id":"choice","source":"owners","fields":["key","value"],"title":"Owner"},
                      {"type":"input","id":"owner","title":"Name"},
                      {"type":"multiline","id":"body","title":"Text"},
                      {"type":"input","id":"tokens","title":"Tokens"}]}]}
        """#)
    }

    @Test func validatesBeforeLoadingSourcesAndPreservesExistingPages() throws {
        let original = try page()
        try NativePresentation.validate(original)
        let legacy = original.updating("navigation",.object(["other":.bool(true)]))
        try NativePresentation.validate(legacy)
        #expect(try PresentationEditor(legacy) == nil)
        let spec = original["navigation"]!["editor"]!
        for bad in [spec.updating("fill",.array([.string("template")])),
                    spec.updating("fields",.array([.string("body"),.string("body")])),
                    spec.updating("version",spec["version"]!.updating("fields",.array([.string("owner"),.string("local")]))),
                    spec.updating("reset",.array([.string("names")])),
                    spec.updating("form",.string("missing")),spec.updating("expression",.string("$result.secret"))] {
            #expect(throws: Error.self) {
                try NativePresentation.validate(original.updating("navigation",.object(["editor":bad])))
            }
        }
        let query = try json(#"[{"id":"owners","input":{"nested":[{"query":"$state.body"}]}}]"#)
        let config = try json(#"{"properties":{"owner":{"type":"string"}}}"#)
        let row = try json(#"{"type":"list","children":[{"type":"input","id":"source","title":"Replace"}]}"#)
        let file = try json(#"{"type":"file","id":"revision","title":"File"}"#)
        for bad in [original.updating("dataSources",query),original.updating("configuration",config),
                    original.updating("layout",.array(original.items("layout")+[row])),
                    original.updating("layout",.array(original.items("layout")+[file])),
                    original.updating("presentationVersion",.number(3))] {
            #expect(throws: Error.self) { try NativePresentation.validate(bad) }
        }
    }
}

extension PresentationEditorTests {
    @Test func explicitPickerDoesNotApplySuggestedFieldsOrChangeOnRefresh() throws {
        let raw = try page()
        let editor = try #require(try PresentationEditor(raw))
        let start = raw["state"]!
        let chosen = start.updating("choice",.string("a"))
        let row = try json(#"{"key":"a","value":"One","body":"private"}"#)
        let data = ["owners":ComponentJSON.array([row])]
        let next = editor.edit(chosen,after:start,data:data)
        #expect(next == chosen.updating("owner",.string("One")))
        #expect(editor.edit(chosen,after:start,data:["owners":.array([row,row])]) == start)
        #expect(editor.edit(next,after:next,data:[:]) == next)
        let action = try json(#"{"input":{"choice":"$state.choice"}}"#)
        #expect(!editor.matchesSelection(action,state:next,data:[:]))
        #expect(editor.matchesSelection(action,state:next,data:data))
        #expect(editor.edit(next.updating("owner",.string("Two")),after:next,data:data).text("choice").isEmpty)
        let picker = try json(#"{"type":"picker","id":"choice"}"#)
        #expect(PageField.valid(picker,value:.string(""),choices:[]))
        #expect(!PageField.valid(picker.updating("required",.bool(true)),value:.string(""),choices:[]))
    }

    @Test func reopenThenAppendEditSaveAndStartFresh() throws {
        let raw = try page()
        let editor = try #require(try PresentationEditor(raw))
        let initial = raw["state"]!.updating("choice",.string("a"))
        let data = ["owners":try json(#"[{"key":"a","value":"One"}]"#)]
        let fields = try json(#"{"status":"ok","owner":"One","body":"$state.other","tokens":"","source":"opaque","local":"A","revision":"4","other":"ignored"}"#)
        var state = try editor.applying("edit",output:fields,to:initial,data:data)
        #expect(state.flag("visible") && state.text("body") == "$state.other")
        #expect(state.text("other") == "keep" && state.text("choice") == "a" && state.text("revision") == "4")
        #expect(editor.nonempty(state))
        let append = try json(#"{"status":"verified","token":"file1","name":"Test 1"}"#)
        state = try editor.applying("append",output:append,to:state,data:data)
        state = try editor.applying("append",output:append.updating("token",.string("file2")),to:state,data:data)
        #expect(state.text("tokens") == "file1,file2" && state.text("names") == "Test 1, Test 1")
        state = editor.edit(state.updating("tokens",.string("file2")),after:state,data:data)
        #expect(state.text("names").isEmpty)
        let save = try json(#"{"status":"verified","local":"A","revision":"5"}"#)
        state = try editor.applying("store",output:save,to:state,data:data)
        #expect(state.text("revision") == "5" && state.text("tokens") == "file2")
        for bad in [fields.updating("body",nil),fields.updating("owner",.number(1)),fields.updating("revision",nil),
                    fields.updating("status",.string("unknown"))] {
            #expect(throws: ComponentPage.Invalid.self) { try editor.applying("edit",output:bad,to:state,data:data) }
        }
        #expect(throws: ComponentPage.Invalid.self) { try editor.applying("append",output:append.updating("status",.string("denied")),to:state,data:data) }
        state = try editor.applying("copy",output:fields.updating("owner",.string("Two")),to:state,data:data)
        #expect(state.text("local").isEmpty && state.text("revision").isEmpty && state.text("choice").isEmpty)
        #expect(try editor.applying("template",output:fields,to:state,data:data) == state)
        #expect(editor.newEntry(state) == raw["state"]!.updating("visible",.bool(true)))
    }

    @Test func writerGrantsAreIndependent() {
        let all: Set<String> = ["inbox","folders","compose","localdrafts","reopen","identities","send","draft","attach","filelist"]
        #expect(InboxAccount.authorized(all,scopes:["mail.list"]) == ["inbox","folders"])
        #expect(InboxAccount.authorized(all,scopes:["mail.draft"]) == ["localdrafts","reopen","draft"])
        #expect(InboxAccount.authorized(all,scopes:["mail.send"]) == ["send","identities"])
        #expect(InboxAccount.authorized(all,scopes:["mail.body","mail.attachment"]) == ["compose","attach","filelist"])
    }
}

extension PresentationEditorTests {
    @Test @MainActor func preserveOnlyTheVerifiedSaveWhenAnIndependentReadIsDenied() async throws {
        let base = try page()
        let save = try json(#"""
        {"id":"save","operation":"save","input":{"owner":"$state.owner","body":"$state.body","tokens":"$state.tokens","source":"$state.source"}}
        """#)
        let send = try json(#"{"id":"publish","operation":"publish","input":{"id":"$result.id","version":"$result.version"}}"#)
        let sources = try json(#"[{"id":"owners","operation":"owners"},{"id":"files","operation":"files"},{"id":"inbox","operation":"inbox"}]"#)
        let raw = base.updating("dataSources",sources).updating("actions",.array(base.items("actions")+[save,send]))
        let page = try ComponentPage(raw,tables:["en":.object([:])])
        let receipt = try json(#"{"status":"verified","id":"one","version":"two"}"#)
        var form = ComponentActionForm()
        form.fields = raw["state"]!.updating("body",.string("personal"))
        for id in ["edit","copy","store","append"] {
            _ = try form.begin(page.action(id)!,row:.null,data:[:],page:page)
            form.result = receipt
            #expect(throws: ComponentPage.Invalid.self) { try form.begin(send,row:.null,data:[:],page:page) }
        }
        _ = try form.begin(save,row:.null,data:[:],page:page)
        form.result = receipt
        let batch = try await PageReadBatch.load(page,fields:form.fields,invoke:{ source in
            if source.fieldID == "owners" { throw ServerError.response(status:403,message:"Denied") }
            if source.fieldID == "inbox" {
                #expect(form.result == receipt)
                let input = try form.begin(send,row:.null,data:[:],page:page)
                #expect(input.text("id") == "one" && input.text("version") == "two")
                #expect(form.result == nil)
                _ = try form.begin(save,row:.null,data:[:],page:page)
                form.result = receipt
            }
            return .object(["status":.string("denied")])
        },accept:{ _ in true },purge:{ form.purge($0,on:page,inbox:true) })
        #expect(batch.failures.count == 3)
        #expect(form.result == nil && form.fields.text("body").isEmpty)
        _ = try form.begin(save,row:.null,data:[:],page:page)
        form.result = receipt
        form.fields = form.fields.updating("body",.string("changed"))
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(send,row:.null,data:[:],page:page) }

        _ = try form.begin(page.action("store")!,row:.null,data:[:],page:page)
        form.result = receipt
        form.purge("files",on:page,inbox:true)
        #expect(form.result == receipt)
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(send,row:.null,data:[:],page:page) }
        let inspect = try json(#"{"id":"inspect","operation":"inspect","input":{"key":"$row.key"}}"#)
        let attach = try json(#"{"id":"append","operation":"append","input":{"key":"$result.key"}}"#)
        let withFiles = try ComponentPage(raw.updating("actions",.array(raw.items("actions")+[inspect])),tables:["en":.object([:])])
        let row = try json(#"{"key":"file1"}"#)
        _ = try form.begin(inspect,row:row,data:[:],page:withFiles)
        form.result = row
        #expect(throws: ComponentPage.Invalid.self) { try form.begin(attach,row:row.updating("key",.string("file2")),data:[:],page:withFiles) }
        _ = try form.begin(inspect,row:row,data:[:],page:withFiles)
        form.result = row
        let request = try form.begin(attach,row:row,data:[:],page:withFiles)
        #expect(request == row)
    }
}

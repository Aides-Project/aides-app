import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct PageFileSourcesTests {
    private func json(_ text:String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from: Data(text.utf8))
    }

    private func fixture() throws -> (ComponentPage, PageFileSources) {
        let page = try ComponentPage(json(#"""
        {"title":"Files","layout":[{"type":"picker","id":"source","source":"files","fields":["handle","name"]}],
         "dataSources":[{"id":"files","operation":"list"},
          {"id":"rows","operation":"inspect","input":{"handle":"$state.source"}},
          {"id":"sections","operation":"inspect","input":{"handle":"$state.source"}},
          {"id":"other","operation":"inspect","input":{"handle":"$state.other"}},
          {"id":"external","operation":"http","input":{"handle":"$state.source"}}]}
        """#))
        let files = PageFileSources(page) { source in
            switch source.text("operation") {
            case "list": .object(["capability":.string("file"), "action":.string("list")])
            case "inspect": .object(["capability":.string("format"), "action":.string("inspect")])
            default: nil
            }
        }
        return (page,files)
    }

    @Test func changingOneHandleOnlyReloadsItsSourcesAndKeepsListTokens() async throws {
        let (page,files) = try fixture()
        let empty = try json(#"{"source":""}"#)
        let chosen = try json(#"{"source":"chosen"}"#)
        var reads = [String]()
        func read(_ fields: ComponentJSON, only: Set<String>? = nil) async throws -> PageReadBatch {
            try await PageReadBatch.load(page,fields:fields,files:files,only:only,invoke:{ source in
                reads.append(source.fieldID)
                let output = source.fieldID == "files" ? #"{"items":[{"handle":"chosen","name":"Report"}],"directory":"output"}"#
                                                      : #"{"version":"v","items":[]}"#
                return .object(["data":try json(output)])
            },accept:{_ in true},purge:{_ in Issue.record("No revocation expected")})
        }
        var data = try await read(empty).data
        #expect(reads == ["files","external"])
        #expect(data["rows"] == nil)
        let picker = try #require(page.controls.first)
        #expect(PageField.options(picker,page:page,data:data,documents:[]).first?.0 == "chosen")
        let dirty = files.changed(from:empty,to:chosen)
        #expect(dirty == ["rows","sections"])
        let update = try await read(chosen,only:dirty)
        data.merge(update.data) { _,new in new }
        #expect(reads == ["files","external","rows","sections"])
        #expect(data["files"]?.text("directory") == "output")
        #expect(files.changed(from:chosen,to:chosen.updating("title",.string("draft"))).isEmpty)
        let cleared = files.clearingPickers(page.controls,fields:chosen)
        #expect(cleared == empty)
        #expect(try await read(cleared,only:files.changed(from:chosen,to:cleared)).data.isEmpty)
        #expect(reads.count == 4)
    }

    @Test func cancelledSelectionCannotAcceptLateRowsOrPurgeNewSelection() async throws {
        let (page,files) = try fixture()
        let task = Task {
            try await PageReadBatch.load(page,fields:.object(["source":.string("A")]),files:files,only:["rows"],
                invoke:{ _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .object(["status":.string("denied")])
                },accept:{_ in Issue.record("Late response"); return true},purge:{_ in Issue.record("Late purge")})
        }
        await #expect(throws:CancellationError.self) { try await task.value }
    }

    @Test func blankCreationAndStagedPreviewHaveIndependentRequirements() throws {
        let blank = try json(#"{"id":"blank","input":{"name":"$state.name"}}"#)
        let edit = try json(#"{"id":"edit","input":{"params":{"version":"$data.rows.version"}}}"#)
        let preview = try json(#"{"id":"preview","input":{"handle":"$result.file"}}"#)
        let save = try json(#"{"id":"save","input":{"handle":"$result.file","directory":"$data.files.directory"}}"#)
        let data = ["files":try json(#"{"directory":"output","items":[]}"#)]
        var form = ComponentActionForm()
        form.fields = try json(#"{"name":"New.docx","source":""}"#)
        #expect(!ComponentActionForm.ready(edit,result:nil,data:data))
        #expect(ComponentActionForm.ready(blank,result:nil,data:data))
        _ = try form.begin(blank,row:.null,data:data)
        let descriptor = try json(#"{"kind":"staged","handle":"opaque","digest":"verified"}"#)
        form.result = .object(["file":descriptor])
        let input = try form.begin(preview,row:.null,data:data)
        #expect(input["handle"] == descriptor)
        form.result = .object(["file":descriptor])
        #expect(!ComponentActionForm.ready(save,result:form.result,data:[:]))
        let saveInput = try form.begin(save,row:.null,data:data)
        #expect(saveInput["handle"] == descriptor && saveInput["directory"] == .string("output"))
        #expect(form.result == nil)
        form.result = .object(["file":descriptor])
        form.fields = form.fields.updating("source",.string("another"))
        #expect(!ComponentActionForm.ready(save,result:form.result,data:data))
        for action in ["inspect","transform","render"] {
            #expect(PageFileSources.preservesSelection(.object(["capability":.string("format"),"action":.string(action)])))
        }
        for action in ["read","preview","create","update","move","delete"] {
            let file = ComponentJSON.object(["capability":.string("file"),"action":.string(action)])
            #expect(PageFileSources.preservesSelection(file) == ["read","preview"].contains(action))
        }
    }
}

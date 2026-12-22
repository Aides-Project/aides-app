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

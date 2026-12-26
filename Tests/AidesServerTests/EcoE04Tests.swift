import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE04Tests {
    func fixture(_ text: String = "中😀文", revision: String = "v1") -> CJ {
        func tab(_ id: String, child: [CJ]) -> CJ {
            let end = text.utf16.count + 2
            let run: CJ = .object(["startIndex":.int(1),"endIndex":.int(end),
                                   "textRun":.object(["content":.string(text + "\n")])])
            let paragraph: CJ = .object(["elements":.array([run]),
                "paragraphStyle":.object(["namedStyleType":.string("HEADING_1")])])
            let element: CJ = .object(["paragraph":paragraph,"startIndex":.int(1),"endIndex":.int(end)])
            return .object(["tabId":.string(id),"title":.string("Notes"),"childTabs":.array(child),
                "documentTab":.object(["body":.object(["content":.array([element])])])])
        }
        return .object(["documentId":.string("doc_A"),"title":.string("Minutes"),"revisionId":.string(revision),
                        "tabs":.array([tab("t.0",child:[tab("t.1",child:[])])])])
    }

    var fields: [String:CJ] {
        ["tab":.string("t.1"),"paragraph":.int(1),"start":.int(1),"end":.int(3),
         "mode":.string("replace"),"text":.string("x"),"rows":.int(2),"columns":.int(2)]
    }

    @Test func nestedDuplicateHeadingsAndUTF16() throws {
        let snapshot = try DocsSnapshot(fixture(), id:"doc_A")
        let results = try snapshot.read(.object(["heading":.string("中😀文")]))
        #expect(results["items"]?.arrayValue?.map { $0["tab"] } == [.string("t.0"),.string("t.1")])
        let patch = try snapshot.patch(.object(fields))
        #expect(patch.after == "中x文")
        let range = patch.requests.first?["deleteContentRange"]?["range"]
        #expect(range == .object(["startIndex":.int(2),"endIndex":.int(4),"tabId":.string("t.1")]))
        #expect(patch.body["writeControl"]?["requiredRevisionId"] == .string("v1"))
        #expect(patch.requests.last?["insertText"]?["location"]?["index"] == .int(2))
        #expect(throws: ComponentAdapterError.invalid) {
            try snapshot.patch(.object(fields.merging(["end":.int(2)]) { _, new in new }))
        }
    }

    @Test func denySubstitutionReadOnlyAndUnstructuredMCP() throws {
        #expect(throws: ComponentAdapterError.denied) { try DocsSnapshot(fixture(),id:"other") }
        var value = try #require(fixture().objectValue)
        value.removeValue(forKey:"revisionId")
        let snapshot = try DocsSnapshot(.object(value),id:"doc_A")
        #expect(throws: ComponentAdapterError.denied) { try snapshot.patch(.object(fields)) }
        #expect(throws: ComponentAdapterError.denied) {
            try DocsSnapshot(.object(["text":.string("outside selection")]),id:"doc_A")
        }
    }
}

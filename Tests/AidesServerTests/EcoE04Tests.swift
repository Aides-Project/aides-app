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
                        "suggestionsViewMode":.string("SUGGESTIONS_INLINE"),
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

private actor DocsExchange {
    var messages = [DocsWorkflow.Call]()
    var after = false
    let agent: Bool
    let conflict, dropReceipt: Bool

    init(agent: Bool, conflict: Bool = false, dropReceipt: Bool = false) {
        self.agent = agent
        self.conflict = conflict
        self.dropReceipt = dropReceipt
    }

    func dispatch(_ call: DocsWorkflow.Call) throws -> CJ {
        messages.append(call)
        let read: DocsWorkflow.Call = agent
            ? .mcp("read_doc",["documentId":.string("doc_A"),"commentsIncluded":.bool(false)])
            : .get("doc_A")
        if call == read {
            let version = after || (conflict && messages.count > 1) ? "v2" : "v1"
            let doc = EcoE04Tests().fixture(after ? "中x文" : "中😀文",revision:version)
            return agent ? .object(["content":doc]) : doc
        }
        if call == .create("Minutes") && !agent {
            return .object(["documentId":.string("doc_A"),"title":.string("Minutes")])
        }
        let body: CJ
        switch call {
        case .mcp("update_doc",let args) where agent && args["documentId"] == .string("doc_A"):
            body = .object(args)
        case .update("doc_A",let value) where !agent: body = value
        default: throw ComponentAdapterError.denied
        }
        guard body["writeControl"]?["requiredRevisionId"] == .string("v1"),
              body["requests"]?.arrayValue?.count == 2,
              body["requests"]?.arrayValue?.last?["insertText"]?["text"] == .string("x")
        else { throw ComponentAdapterError.invalid }
        after = true
        if dropReceipt { throw ComponentAdapterError.unknown }
        return .object(["documentId":.string("doc_A"),"replies":.array([.object([:]),.object([:])]),
                        "writeControl":.object(["requiredRevisionId":.string("v2")])])
    }
}

extension EcoE04Tests {
    @Test(arguments:[false,true])
    func approvedRoundTrip(agent: Bool) async throws {
        let wire = DocsExchange(agent:agent)
        let workflow = DocsWorkflow(agent:agent,scope:UUID().uuidString,send:{ try await wire.dispatch($0) })
        let review = try await workflow.run("preview",id:"doc_A",input:.object(fields))
        var update = fields
        update["review"] = review["review"]
        let result = try await workflow.run("commit",id:"doc_A",input:.object(update))
        #expect(result["verified"] == .bool(true))
        #expect(await wire.messages.count == 4)
        #expect(result["before"] == nil)
    }

    @Test(arguments:[false,true])
    func staleOrInterruptedNoReplay(conflict: Bool) async throws {
        let wire = DocsExchange(agent:false,conflict:conflict,dropReceipt:!conflict)
        let workflow = DocsWorkflow(agent:false,scope:"one",send:{ try await wire.dispatch($0) })
        let review = try await workflow.run("preview",id:"doc_A",input:.object(fields))
        var update = fields
        update["review"] = review["review"]
        await #expect(throws:conflict ? ComponentAdapterError.conflict : .unknown) {
            try await workflow.run("commit",id:"doc_A",input:.object(update))
        }
        #expect(await wire.messages.count == (conflict ? 2 : 3))
        await #expect(throws:ComponentAdapterError.conflict) {
            try await workflow.run("commit",id:"doc_A",input:.object(update))
        }
    }

    @Test func creationRequiresHumanAndRecheck() async throws {
        let wire = DocsExchange(agent:false)
        let input: CJ = .object(["title":.string("Minutes")])
        let created = try await DocsWorkflow(agent:false,scope:"one",send:{ try await wire.dispatch($0) }).create(input)
        #expect(created["id"] == .string("doc_A"))
        await #expect(throws:ComponentAdapterError.invalid) {
            try await DocsWorkflow(agent:true,scope:"two",send:{ try await wire.dispatch($0) }).create(input)
        }
        #expect(await wire.messages == [.create("Minutes"),.get("doc_A")])
    }

    @Test func ticketExpiryScopeAndReplay() async throws {
        let tickets = DocsReviews(), now = Date()
        let ticket = try await tickets.issue("before",now:now)
        await #expect(throws:ComponentAdapterError.conflict) { try await tickets.consume(ticket,digest:"after") }
        await #expect(throws:ComponentAdapterError.conflict) { try await tickets.consume(ticket,digest:"before") }
        let expired = try await tickets.issue("bound",now:now)
        await #expect(throws:ComponentAdapterError.conflict) {
            try await tickets.consume(expired,digest:"bound",now:now.addingTimeInterval(301))
        }
    }

    @Test(arguments:["bold","italic","underline","table","append"])
    func minimalPatch(mode: String) throws {
        var edit = fields
        edit["mode"] = .string(mode)
        if mode != "append" { edit["text"] = .string("") }
        if mode == "append" || mode == "table" { edit["start"] = .int(0); edit["end"] = .int(0) }
        let snapshot = try DocsSnapshot(fixture(),id:"doc_A")
        let patch = try snapshot.patch(.object(edit))
        #expect(patch.requests.count == 1)
        let op = try #require(patch.requests.first)
        if mode == "table" { #expect(op["insertTable"]?["location"]?["index"] == .int(5)) }
        else if mode == "append" { #expect(op["insertText"]?["location"]?["index"] == .int(5)) }
        else { #expect(op["updateTextStyle"]?["fields"] == .string(mode)) }
    }
}

extension EcoE04Tests {
    @Test func approvalOmitsTicket() throws {
        let token = UUID().uuidString
        var edit = fields
        edit["review"] = .string(token)
        let summary = try EcoE04.summary(.object(edit),account:"Team A",id:"doc_A",operation:"commit")
        #expect(summary.contains("Team A") && summary.contains("doc_A") && summary.contains("t.1"))
        #expect(summary.contains("UTF-16 [1, 3)") && !summary.contains(token))
        #expect(throws: ComponentAdapterError.invalid) {
            try EcoE04.summary(.object(edit),account:"Team B",id:nil,operation:"commit")
        }
    }
}

extension EcoE04Tests {
    @Test func viewerProjectionCanBeReadButNeverEdited() throws {
        var raw = try #require(fixture().objectValue)
        raw["suggestionsViewMode"] = .string("PREVIEW_WITHOUT_SUGGESTIONS")
        let snapshot = try DocsSnapshot(.object(raw),id:"doc_A")
        let preview = try snapshot.read(.object(["tab":.string("t.1"),"paragraph":.int(1),
                                                 "start":.int(1),"end":.int(3)]))
        #expect(preview["items"]?.arrayValue?.first?["text"] == .string("😀"))
        #expect(preview["items"]?.arrayValue?.first?["editable"] == .bool(false))
        #expect(throws:ComponentAdapterError.denied) { try snapshot.patch(.object(fields)) }
    }
}

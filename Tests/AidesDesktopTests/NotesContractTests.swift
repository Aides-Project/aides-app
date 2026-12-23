import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

struct NotesFixture {
    let workspace = UUID(), device = UUID(), binding = UUID(), area = UUID()
    let generation = UUID(), installation = UUID(), project = UUID()
    let handles = NotesHandles(key: SymmetricKey(size: .bits256))

    func call(_ operation: String, _ fields: [String: ComponentJSON] = [:], resource: String = "grant",
              approved: Bool = true, caller: String = "view", otherDevice: Bool = false,
              otherGeneration: Bool = false, otherProject: Bool = false) -> AppleInvocation {
        let selection = operation == "selectSource"
        return AppleInvocation(workspace: workspace, origin: UUID(), host: nil,
            approver: approved ? UUID() : nil, target: otherDevice ? UUID() : device,
            area: area, project: otherProject ? UUID() : project, component: "notes",
            installation: installation, binding: binding, generation: otherGeneration ? UUID() : generation,
            resource: selection ? "" : resource, profile: "apple.notes", operation: operation, input: .object(fields),
            mutation: ["create", "append", "update", "open"].contains(operation), authorization: selection, caller: caller)
    }
}

struct NotesContractTests {
    @Test func handlesAreScopedToDeviceResourceActionAndGeneration() throws {
        let f = NotesFixture()
        let root = NotesScope(account: "private-account", folders: ["one", "two"], labelDigest: "test",
                             actions: ["get"], project: f.project)
        let grant = try f.handles.resource(root, for: f.call("selectSource"))
        let request = f.call("get", resource: grant)
        let id = try f.handles.handle("device://private-id", for: request)
        #expect(!id.contains("private-id") && !grant.contains("private-account"))
        #expect(try f.handles.scope(request) == root)
        #expect(try f.handles.nativeID(NotesInput(f.call("get", ["id": .string(id)], resource: grant))) == "device://private-id")
        for invalid in [f.call("list", resource: grant), f.call("get", resource: grant, otherDevice: true),
                        f.call("get", resource: grant, otherGeneration: true),
                        f.call("get", resource: grant, otherProject: true), f.call("get", resource: id)] {
            #expect(throws: AppleFailure.revoked) { try f.handles.scope(invalid) }
        }
        #expect(throws: AppleFailure.revoked) { try NotesFixture().handles.scope(request) }
        #expect(throws: AppleFailure.revoked) {
            try f.handles.nativeID(NotesInput(f.call("get", ["id": .string(id)], resource: "another")))
        }
    }

    @Test func inputIsClosedAndTyped() throws {
        let f = NotesFixture()
        for request in [f.call("list", ["query": .string("x")]), f.call("search", ["query": .null]),
                        f.call("list", ["limit": .number(26)]), f.call("list", ["offset": .number(2.5)]),
                        f.call("get", ["id": .string("x"), "folder": .string("elsewhere")]),
                        f.call("create", ["text": .string("bad\0")]), f.call("append", ["text": .string("x")]),
                        f.call("update", ["text": .string("x"), "id": .string("x")]),
                        f.call("create", ["text": .string("x")], approved: false),
                        f.call("open", ["id": .string("x"), "currentTitle": .string("test")], caller: "agent")] {
            #expect(throws: AppleFailure.self) { try NotesInput(request) }
        }
        #expect(try NotesInput(f.call("search", ["query": .string("中文")])).query == "中文")
        #expect(try NotesInput(f.call("create", ["text": .string("a\r\nb")])).text == "a\nb")
    }

    @Test func escapesTextEvenWhenPunctuationHasCombiningMarks() {
        let text = "<\u{0301}>&\u{0301}x>\u{0301}"
        let html = NotesText.html(text)
        #expect(html == "<div>&lt;\u{0301}&gt;&amp;\u{0301}x&gt;\u{0301}</div>")
        #expect(NotesText.simple(html: html, text: text))
    }

    @Test func onlyVerifiablyPlainMarkupIsWritable() {
        for string in ["First\n第二行", "<script>alert(1)</script>&amp;\t'", "abc\n\ndef", "🌿\n"] {
            let html = NotesText.html(string)
            #expect(!html.contains("<script>"))
            #expect(NotesText.simple(html: html, text: string))
        }
        for html in ["<table>X</table>", "<div class='checklist'>X</div>", "<li>X</li>", "<b>X</b>",
                     "<div><img src='https://example.invalid'>X</div>", "<div>X", "<div>Y</div>",
                     "<object>X</object>", "<a href='x'>X</a>", "<div><span>X</span></div>"] {
            #expect(!NotesText.simple(html: html, text: "X"))
        }
        #expect(!NotesText.accepts("\u{fffc}"))
        #expect(!NotesText.accepts(String(repeating: "a", count: 65_537)))
        #expect(NotesText.prefix("A😊", bytes: 3) == "A")
    }
}

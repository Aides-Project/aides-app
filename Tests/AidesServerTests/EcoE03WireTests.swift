import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoE03WireTests {
    @Test func htmlAndSinglePatchAreHostConstructed() throws {
        let root = try ServiceEndpoint(official:OneNoteWire.base)
        let create = ServiceCommand.oneNoteCreate(title:"A & B",text:"<img src=x>\n会议")
        let path = ["sections","0-abc!123","pages"]
        let plan = try create.prepare(on:root,path:path,action:"create",headers:[:],profile:"onenote")
        #expect(plan.method == "POST")
        #expect(plan.headers["content-type"] == "text/html; charset=utf-8")
        let html = String(decoding:try #require(plan.body),as:UTF8.self)
        #expect(html.contains("A &amp; B"))
        #expect(html.contains("<p>&lt;img src=x&gt;<br />会议</p>"))
        let target = "p:{33f8a242-7c33-4bb2-90c5-8425a68cc5bf}{40}"
        for id in ["body",target] {
            let command = ServiceCommand.oneNotePatch(target:id,text:"<script>")
            let update = try command.prepare(on:root,path:["pages","A","content"],action:"update",headers:[:],profile:"onenote")
            #expect(update.method == "PATCH")
            let patches = try JSONDecoder().decode([[String:String]].self,from:#require(update.body))
            #expect(patches == [["target":id,"action":id == "body" ? "append":"replace","content":"<p>&lt;script&gt;</p>"]])
        }
    }

    @Test func noHostOrActionEscape() throws {
        let root = try ServiceEndpoint(official:OneNoteWire.base)
        let command = ServiceCommand.oneNotePatch(target:"body",text:"minutes")
        let path = ["pages","A","content"]
        for p in [["sections","A","pages"],["pages","..","content"],["pages","id/evil","content"]] {
            #expect(throws: (any Error).self) { try command.prepare(on:root,path:p,action:"update",headers:[:],profile:"onenote") }
        }
        for id in ["title","#id","p:{bad}{1}","body\n","img","table"] {
            #expect(throws: (any Error).self) {
                try OneNoteWire.plan(.oneNotePatch(target:id,text:"x"),path:path,action:"update")
            }
        }
        #expect(throws: (any Error).self) { try command.prepare(on:root,path:path,action:"read",headers:[:],profile:"onenote") }
        #expect(throws: (any Error).self) { try command.prepare(on:root,path:path,action:"update",headers:[:],profile:"mstodo") }
        #expect(throws: (any Error).self) {
            try command.prepare(on:ServiceEndpoint(official:"https://graph.microsoft.com/v1.0"),path:path,action:"update",headers:[:],profile:"onenote")
        }
    }
}

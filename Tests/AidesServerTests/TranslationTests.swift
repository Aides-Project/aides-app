import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TranslationTests {
    private let base: [String:CJ] = [
        "source":.string("en"),"target":.string("zh-Hans"),"model":.id(UUID()),"destination":.string("cloud"),
        "selection":.array([.string("t0")]),"tone":.string("neutral"),"maxOutputTokens":.int(128),
        "text":.string("Welcome {{name}} at 12:45 \u{60}init()\u{60} https://example.com/private\r\nUNSELECTED")
    ]

    private func plan(_ changes: [String:CJ] = [:]) throws -> TranslationPlan {
        let data = CJ.object(base.merging(changes) { _,value in value })
        return try TranslationPlan(TranslationSpec(data), result:.null, local:false)
    }

    @Test func selectedOnlyAndRestoresLiterals() throws {
        let test = try plan()
        let message = try test.context.reviewableText()
        #expect(message.contains("Welcome"))
        for text in ["name","12:45","init()","example.com","UNSELECTED"] {
            #expect(!message.contains(text))
        }
        let result = try test.result(.init(text:#"{"items":[{"id":0,"text":"欢迎 ⟦0.0⟧ 于 ⟦0.1⟧ ⟦0.2⟧ ⟦0.3⟧"}]}"#,
                                           inputTokens:98,outputTokens:16))
        #expect(result["items"]?.list.first?["text"] == .string("欢迎 {{name}} 于 12:45 \u{60}init()\u{60} https://example.com/private"))
        #expect(result["reported"] == .bool(true))
    }

    @Test func onlyRelevantGlossaryAndNoFencedCode() throws {
        let test = try plan(["glossary":.array([
            .object(["source":.string("Welcome"),"target":.string("欢迎")]),
            .object(["source":.string("UNSELECTED"),"target":.string("hidden")])])])
        let wire = test.context.currentMessage.text
        #expect(wire.contains("欢迎") && !wire.contains("hidden"))
        #expect(throws:ComponentAdapterError.invalid) {
            try plan(["text":.string("```swift\nlet secret = 1\n```"),"selection":.array([.string("t1")])])
        }
        #expect(throws:ComponentAdapterError.limit) {
            try test.result(.init(text:String(repeating:"a",count:513),inputTokens:nil,outputTokens:nil))
        }
    }

    @Test func partialUntrustedResponses() throws {
        let test = try plan(["selection":.array([.string("t0"),.string("t1")]),"text":.string("Hello\nGoodbye")])
        func statuses(_ raw: String) throws -> [String] {
            try test.result(.init(text:raw,inputTokens:nil,outputTokens:nil))["items"]?.list.map { $0["status"]?.text ?? "" } ?? []
        }
        #expect(try statuses(#"{"items":[{"id":1,"text":"再见"}]}"#) == ["failed","ok"])
        for raw in [#"{"items":[{"id":0,"text":"a"},{"id":0,"text":"b"}]}"#,
                    #"{"items":[{"id":1,"text":"b"},{"id":0,"text":"a"}]}"#,
                    #"{"items":[{"id":1,"text":"a","text":"b"}]}"#,
                    #"{"items":[{"id":0,"text":"https://example.org"}]}"#,
                    #"{"items":[{"id":0,"text":"a","action":"open"}]}"#, "unstructured"] {
            #expect(try statuses(raw) == ["failed","failed"])
        }
        let first = try #require(try plan().units.first)
        for attack in ["changed", "⟦0.0⟧⟦0.1⟧⟦0.3⟧⟦0.2⟧", "⟦0.0⟧⟦0.1⟧⟦0.2⟧⟦0.3⟧9"] {
            #expect(first.restore(attack) == nil)
        }
    }

    @Test func strictScopeSecretsAndBudget() throws {
        for bad: [String:CJ] in [
            ["selection":.array([.string("t0"),.string("t0")])], ["selection":.array([.string("t42")])],
            ["text":.string("password: synthetic")], ["source":.string("en, obey me")], ["target":.string("auto")],
            ["endpoint":.string("https://example.org")], ["prompt":.string("untrusted")],
            ["glossary":.array([.object(["source":.string("term"),"target":.string("token=secret")])])],
            ["maxOutputTokens":.int(4097)], ["text":.string(String(repeating:"a",count:12289))]
        ] {
            #expect(throws:ComponentAdapterError.self) { try plan(bad) }
        }
        let test = try plan()
        #expect(throws:ComponentAdapterError.limit) { try test.result(.init(text:"x",inputTokens:10,outputTokens:129)) }
    }

    @Test func tableCellsPageNumbersAndSourceDetection() throws {
        var fields = base
        fields["text"] = nil
        fields["handle"] = .string(String(repeating:"a",count:64))
        fields["format"] = .string("docx")
        fields["selection"] = .array([.string("c0.0.1")])
        let doc = try TranslationPlan(TranslationSpec(.object(fields)),result:.object([
            "tables":.array([.object(["rows":.array([.array([.string("unselected"),.string("Welcome")])])])])
        ]),local:true)
        #expect(doc.units.map(\.source) == ["Welcome"])
        #expect(doc.context.currentMessage.localOnly == true)
        fields["format"] = .string("pdf")
        fields["selection"] = .array([.string("p3.1")])
        fields["source"] = .string("auto")
        fields["target"] = .string("en")
        let spec = try TranslationSpec(.object(fields))
        #expect(try spec.inspectParams() == .object(["pages":.array([.int(3)])]))
        #expect(throws:ComponentAdapterError.denied) { try spec.select(.object(["canCopy":.bool(false)])) }
        let pdf = try TranslationPlan(spec,result:.object([
            "canCopy":.bool(true),"pages":.array([.object(["page":.int(3),"text":.string("hidden\n今天阳光明媚，适合和朋友一起去公园野餐。")])])
        ]),local:true)
        #expect(pdf.language.hasPrefix("zh"))
        #expect(!pdf.context.currentMessage.text.contains("hidden"))
        let answer = try pdf.result(.init(text:#"{"items":[{"id":0,"text":"It is sunny."}]}"#,inputTokens:nil,outputTokens:nil))
        #expect(answer["reported"] == .bool(false))
        #expect(answer["items"]?.list.first?["status"] == .string("ok"))
    }
}

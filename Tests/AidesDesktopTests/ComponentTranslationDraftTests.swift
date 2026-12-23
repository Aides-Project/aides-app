import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentTranslationDraftTests {
    static let local = ModelProfile(name:"Local",kind:.mlx,endpoint:"",model:"fixture",downloadAvailable:true)

    @Test func explicitUUIDWithoutFallback() throws {
        var state = AppState()
        let routes = [CloudConnectionMethod.openAIKey,.chatGPTSubscription,.qwenTokenPlan]
            .map { CloudConnection(method:$0,isEnabled:true) }
        state.cloudConnections = routes
        state.models = [Self.local] + routes.map {
            ModelProfile(name:"Duplicate",kind:$0.method.kind,endpoint:"",model:"mock",hasCredential:true,connectionID:$0.id)
        } + [ModelProfile(name:"Absent",kind:.mlx,endpoint:"",model:"mock",downloadAvailable:false)]
        let choices = TranslationDraft.models(in:state)
        #expect(choices.map(\.id) == [Self.local.id,state.models[1].id])
        var draft = TranslationDraft(target:"zh-Hans",text:"hi")
        let units = TranslationSegment.lines(draft.text)
        draft.selected = ["t0"]
        #expect(draft.input(for:units,models:choices) == nil)
        draft.model = choices[1].id
        let payload = try #require(draft.input(for:units,models:choices))
        #expect(payload.text("model") == choices[1].id.uuidString)
        #expect(payload.text("destination") == "cloud")
        state.cloudConnections?[0].isEnabled = false
        #expect(draft.input(for:units,models:TranslationDraft.models(in:state)) == nil)
    }

    @Test func filteredLinesPreserveIDsAndCodeFences() throws {
        let fence = "```"
        var draft = TranslationDraft(model:Self.local.id,target:"en",
            text:"omit\r\n\r\none\r\(fence)\ncode\n\(fence)\n \nlast\n")
        draft.segments = TranslationSegment.lines(draft.text)
        #expect(draft.segments.map(\.id) == ["t0","t2","t7"])
        draft.selected = ["t2","t7"]
        let value = try #require(draft.input(for:draft.selection,models:[Self.local]))
        #expect(value.text("text") == "\n\none\n\n\n\n\nlast\n")
        #expect(value.text("destination") == "local")
        #expect(value.strings("selection") == ["t2","t7"])
        draft.target = "invalid"
        #expect(draft.input(for:draft.selection,models:[Self.local]) == nil)
        draft.target = "zh-Hant"
        draft.terms = [.init(source:"a",target:"A"),.init(source:"a",target:"X")]
        #expect(draft.input(for:draft.selection,models:[Self.local]) == nil)
        draft.terms = []
        draft.text = String(repeating:"我",count:4097)
        draft.selected = ["t0"]
        #expect(draft.input(for:TranslationSegment.lines(draft.text),models:[Self.local]) == nil)
        draft.text = Array(repeating:"hello",count:33).joined(separator:"\n")
        draft.segments = TranslationSegment.lines(draft.text)
        draft.selected = Set(draft.segments.map(\.id))
        #expect(draft.input(for:draft.selection,models:[Self.local]) == nil)
    }

    @Test func retryKeepsEditsAndRejectsMisalignment() throws {
        let units = TranslationSegment.lines("a\nb\nc")
        var result = TranslationResult(units:units)
        func merge(_ rows: [ComponentJSON], reported: Bool = false) throws {
            try result.merge(.object(["source":.string("en"),"target":.string("fr"),"items":.array(rows),
                "inputTokens":.number(10),"outputTokens":.number(2),"reported":.bool(reported)]),
                source:"auto",target:"fr")
        }
        let rows = units.map { ComponentJSON.object(["id":.string($0.id),"source":.string($0.source),
            "status":.string("ok"),"text":.string("ok")]) }
        #expect(throws:(any Error).self) { try merge(rows.reversed()) }
        #expect(throws:(any Error).self) { try merge(Array(rows.dropFirst())) }
        #expect(result.usage.isEmpty)
        try merge([rows[0],rows[1].updating("status",.string("failed")).updating("text",.string("")),rows[2]])
        #expect(!result.complete && result.retry.map(\.id) == ["t1"])
        result.edits["t0"] = "edited"
        #expect(throws:(any Error).self) { try merge([rows[1].updating("source",.string("wrong"))]) }
        try merge([rows[1]],reported:true)
        #expect(result.complete && result.plain == "edited\nok\nok")
        #expect(result.usage[0] == nil && result.usage[1]?.0 == 10)
    }

    @Test func selectedTableGridNeverExportsUnselectedValues() throws {
        let doc = ComponentJSON.object(["paragraphs":.array([
            .object(["anchor":.string("p0"),"text":.string("Hello")])]),
            "tables":.array([.object(["rows":.array([.array([.string("secret"),.string("hi")]),
                .array([.string("a"),.string("b")])])])])])
        let units = try TranslationSegment.inspect(doc,format:"docx")
        #expect(units.map(\.id) == ["p0","c0.0.0","c0.0.1","c0.1.0","c0.1.1"])
        var result = TranslationResult(units:units.filter { $0.id != "c0.0.0" })
        result.edits = ["p0":"你好","c0.0.1":"嗨","c0.1.0":"一","c0.1.1":"二"]
        #expect(result.blocks[1].items("rows") == [.array([.string(""),.string("嗨")]),.array([.string("一"),.string("二")])])
        #expect(!result.plain.contains("secret"))
    }

    @Test func pdfChecksExactPagesAndCopyPermission() throws {
        let pdf = ComponentJSON.object(["canCopy":.bool(true),"pages":.array([
            .object(["page":.number(2),"text":.string("Hi\n\nbye")])])])
        let units = try TranslationSegment.inspect(pdf,format:"pdf",pages:[2])
        #expect(units.map(\.id) == ["p2.0","p2.2"])
        #expect(throws:(any Error).self) { try TranslationSegment.inspect(pdf,format:"pdf",pages:[1]) }
        #expect(throws:(any Error).self) {
            try TranslationSegment.inspect(pdf.updating("canCopy",.bool(false)),format:"pdf",pages:[2])
        }
        var result = TranslationResult(units:units)
        result.edits = ["p2.0":"你好","p2.2":"再见"]
        #expect(result.plain == "[p2.0] 你好\n[p2.2] 再见")
        #expect(result.blocks[1].text("text") == "[p2.2] 再见")
        #expect(TranslationDraft(pages:"1,1").pageNumbers == nil)
    }
}

extension ComponentTranslationDraftTests {
    @Test func appleUsesOnlyTheExplicitPairAndSelectedText() throws {
        var draft = TranslationDraft(model: Self.local.id, source: "en", target: "zh-Hans",
            terms: [.init(source: "private", target: "secret")], text: "one\nprivate\ntwo")
        draft.segments = TranslationSegment.lines(draft.text)
        draft.selected = ["t0", "t2"]
        let pair = try #require(TranslationLanguages(draft))
        let fields = ComponentJSON.object(["source": .string("en"), "target": .string("zh-Hans")])
        #expect(pair.input == fields)
        #expect(pair.request(draft) == fields.updating("text", .string("one\ntwo")))
        draft.text = "changed"
        #expect(pair.request(draft) == nil)
        draft.file = .object(["handle": .string("private")])
        #expect(pair.request(draft) == fields.updating("text", .string("one\ntwo")))
        draft.target = "fr"
        #expect(pair.request(draft) == nil)
        for value in ["auto", "fr", "", "zh_cn"] {
            draft.source = value
            #expect(TranslationLanguages(draft) == nil)
        }
    }

    @Test func appleRejectsOversizeRequestsAndWrongReplies() throws {
        var draft = TranslationDraft(source: "en", target: "fr")
        let pair = try #require(TranslationLanguages(draft))
        for value in ["\u{0}hidden", String(repeating: "a", count: 12_287) + "\nb",
                      Array(repeating: "a", count: 33).joined(separator: "\n")] {
            draft.text = value
            draft.segments = TranslationSegment.lines(value)
            draft.selected = Set(draft.segments.map(\.id))
            #expect(pair.request(draft) == nil)
        }
        draft.text = "one\ntwo"
        draft.segments = TranslationSegment.lines(draft.text)
        draft.selected = ["t0", "t1"]
        let reply = pair.input.updating("engine", .string("apple")).updating("status", .string("installed"))
            .updating("text", .string("un, deux"))
        let result = try TranslationResult(apple: reply, languages: pair, draft: draft)
        #expect(result.complete && result.plain == "un, deux" && result.usage.isEmpty)
        #expect(result.units.first?.source == draft.text && result.detected == "en")
        for (key, value) in [("target", "zh"), ("source", "zh"), ("engine", "cloud"),
                             ("status", "supported"), ("text", " "), ("text", String(repeating: "Z", count: 65_537))] {
            #expect(throws: (any Error).self) {
                try TranslationResult(apple: reply.updating(key, .string(value)), languages: pair, draft: draft)
            }
        }
    }
}

import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct PresentationProposalTests {
    private let offer = PresentationOffer(kinds: MessageBlock.supportedKinds, sources: ["R1", "R2"])

    private func envelope(_ blocks: String, summary: String = "Two days of practice.") -> String {
        offer.header + "\n" + #"{"summary":"\#(summary)","blocks":[\#(blocks)]}"#
    }

    @Test func syntaxIsReplyScopedAndDoesNotAdvertiseAuthority() {
        let other = PresentationOffer(kinds: offer.kinds)
        #expect(offer.header != other.header)
        #expect(offer.instruction.contains(offer.header))
        #expect(offer.kinds.isDisjoint(with: ["plan", "agents", "command", "tests", "diff"]))
        #expect(other.kinds.isDisjoint(with: ["file", "gallery", "citation", "component"]))
        let forged = PresentationOffer(kinds: ["file"], sources: ["https://example.com", "/tmp/path", "R1\nattack", ""])
        #expect(forged.instruction.isEmpty)
        let good = envelope(#"{"kind":"markdown","text":"Hello"}"#)
        #expect(PresentationProposal.parse(good, offer: offer).blocks.count == 1)
        for stale in [other, nil] {
            let parsed = PresentationProposal.parse(good, offer: stale)
            #expect(parsed.blocks.isEmpty)
            #expect(!parsed.text.contains("Hello"))
            #expect(!parsed.text.contains(offer.header))
        }
    }

    @Test func plainAndTeachingRepliesDoNotBecomeArtifacts() {
        let data = #"{"kind":"canvas","payload":{"script":"alert(1)"}}"#
        for sample in [data, "~~~json\n\(data)\n~~~"] {
            #expect(PresentationProposal.parse(sample, offer: nil).text == sample)
            let malformed = PresentationProposal.parse(sample, offer: offer)
            #expect(malformed.blocks.isEmpty && !malformed.text.contains("alert(1)"))
        }
        for plain in ["您好。", "AIDES is helpful.", "$x = 1$"] {
            for mode in [offer, nil] {
                let parsed = PresentationProposal.parse(plain, offer: mode)
                #expect(parsed.text == plain)
                #expect(parsed.materialize() == nil)
            }
        }
        let teaching = "~~~json\n" + envelope(data) + "\n~~~"
        #expect(PresentationProposal.parse(teaching, offer: offer).blocks.isEmpty)
        let reserved = PresentationProposal.parse("R1 和 R12 与 R2", offer: offer)
        #expect(!reserved.isPlainAnswer && reserved.blocks.isEmpty)
        let bare = #"{"summary":"no header","blocks":[{"kind":"canvas","payload":{"script":"alert(1)"}}]}"#
        #expect(!PresentationProposal.parse(bare, offer: offer).text.contains("alert(1)"))
    }

    @Test func optionalDocumentDisplayDoesNotRequireAnEnvelopeForPlainText() throws {
        // Ordinary document synthesis does not authorize a canvas. Reference
        // labels here are inert text, even when the model chose display.
        let docs = PresentationOffer(kinds: ["markdown", "code", "citation", "chart", "file", "table"],
                                     sources: ["R1", "R2"])
        let text = "Review complete. [R1] and [R2]\n\n**Latest** 29\n\n- Change: −6."
        let token = try #require(docs.header.split(separator: " ").last)
        for mode in [docs, PresentationOffer(kinds: [])] {
            let plain = PresentationProposal.parse(text, offer: mode)
            #expect(plain.isPlainAnswer && plain.blocks.isEmpty)
            #expect(plain.text.utf8.elementsEqual(text.utf8))
            for damaged in [text + "\n" + docs.header, docs.header + "\n" + text,
                            text + #"\n{"blocks":[{"kind":"citation","source":"R1"}]}"#,
                            #"{"summary":"partial","blocks":["#] {
                let invalid = PresentationProposal.parse(damaged, offer: mode)
                #expect(!invalid.isPlainAnswer && invalid.blocks.isEmpty)
                #expect(!invalid.text.contains(token) && !invalid.text.contains("Review complete"))
            }
        }
    }

    @Test func ordinaryJSONStaysByteExactRegardlessOfSourceAvailability() {
        let modes: [PresentationOffer?] = [
            nil, PresentationOffer(kinds: ["markdown", "canvas", "chart"]),
            PresentationOffer(kinds: ["markdown", "code", "chart", "table", "citation"], sources: ["R1"]), offer
        ]
        for text in [
            #"{"status":"open"}"#, #"{"summary":"open","state":"active"}"#, #"{"payload":"open"}"#,
            #"{"blocks":3,"seconds":60}"#, #"{"script":"Latin","country":"France"}"#,
            #"{"value":"{\"script\":\"Arabic\",\"locale\":\"ar\"}"}"#,
            #"[{"summary":"warm-up","blocks":4},{"initialState":"open","state":"closed"}]"#,
            "~~~json\n{\"script\":\"Cyrillic\",\"count\":3}\n~~~",
            " \r\n[{\"payload\":{\"status\":\"e\u{301}\"}}, {\"count\":2}]\n",
            "```json\n{\"status\":\"open\"}\n```", "~~~json\r\n{\"payload\":\"open\"}\r\n~~~",
            "```js\nconst result = {\"status\":\"open\"};\n```",
            #"{"source":"untrusted","status":"open"}"#
        ] {
            for mode in modes {
                let result = PresentationProposal.parse(text, offer: mode)
                #expect(result.text.utf8.elementsEqual(text.utf8))
                #expect(result.isPlainAnswer && result.blocks.isEmpty)
                let display = result.materialize { _ in
                    Issue.record("Ordinary data must not resolve a source")
                    return nil
                }
                #expect(display == nil)
            }
        }
    }

    @Test func unframedOrDamagedProtocolCannotMasqueradeAsOrdinaryData() throws {
        for mode in [offer, PresentationOffer(kinds: ["markdown", "chart", "canvas"])] {
            let nonce = String(try #require(mode.header.split(separator: " ").last))
            for raw in [
                mode.header + "\n" + #"{"status":"open"}"#,
                mode.header + "\n" + #"{"summary":"incomplete","blocks":["#,
                #"{"note":"\#(nonce)"}"#,
                #"{"kind":"citation","source":"R1","fallback":"invented"}"#,
                #"{"summary":"ignored","blocks":[]}"#,
                #"{"blocks":[{"kind":"citation","source":"R1"}],"seconds":60}"#,
                #"{"script":"return {state};","country":"France"}"#,
                #"{"initialState":{"private":1},"state":"closed"}"#,
                #"{"value":"{\"script\":\"private\""}"#,
                #"{"summary":"ignored","blocks":"#,
                #"{"payload":[{"\u0073cript":"private"}]}"#,
                #"[{"\u0073cript":"private"}]"#,
                #"{"value":"{\"script\":\"private\"}"}"#,
                "```json\n{\"payload\":{\"initialState\":{},\"script\":\"private\"}}\n```"
            ] {
                let result = PresentationProposal.parse(raw, offer: mode)
                #expect(!result.isPlainAnswer && result.blocks.isEmpty && result.materialize() == nil)
                #expect(result.text != raw && !result.text.contains(nonce) && !result.text.contains("private"))
            }
        }
    }

    @Test func truncatedNegotiatedDataNeverBecomesAPlainAnswer() {
        let marker = "AIDES-PRESENTATION/"
        let sample = #"{"summary":"s","blocks":[]}"#
        var failures = ["AIDES-PRESENTA", #"{"summar"#, "intro\nAIdes-PRe\n", #"{"BLOCK"#,
                        #"{"summary""#, #"{"\u0073ummar"#, "~~~json\n{  \"b", #"text {"s"#]
        failures.append("AIDES-PRESENTA followed by Aides-Project")
        for index in marker.indices.dropFirst("AIDES-".count) {
            failures.append(String(marker[..<index]).lowercased())
        }
        for index in sample.indices.dropFirst() {
            failures.append(String(sample[..<index]))
        }
        for input in failures {
            let proposal = PresentationProposal.parse(input, offer: offer)
            #expect(proposal.text != input)
            #expect(!proposal.isPlainAnswer)
            #expect(proposal.blocks.isEmpty)
        }
        for input in ["AIDES", "Aides-Powered", "Aides is ready.", "Aides-Project", "Answer {x, y}", "你好。"] {
            let proposal = PresentationProposal.parse(input, offer: offer)
            #expect(proposal.text == input)
            #expect(proposal.isPlainAnswer)
        }
        for source in ["AIDES-PRESENTA", #"{"summar"#, "~~~json\n{\"summary\":\"code\"}\n~~~"] {
            #expect(PresentationProposal.parse(source, offer: nil).text == source)
        }
    }

    @Test func anUnframedLocalModelChartIsNotAPlainTextResult() {
        // Recorded from a small local model given synthetic practice times
        // of 20 and 30 minutes. Its invented weekly series is not evidence.
        let sample = #"{"kind":"line","title":"minutes","sample":true,"points":[{"x":20,"y":15,"label":"Week 1"},{"x":30,"y":15,"label":"Week 2"}],"dataPoints":[15,15]}"#
        let proposal = PresentationProposal.parse(sample, offer: offer)
        #expect(!proposal.isPlainAnswer)
        #expect(!proposal.text.contains("Week 1"))
        #expect(proposal.blocks.isEmpty)
        #expect(PresentationProposal.parse(sample, offer: nil).text == sample)
    }

    @Test func onlyHostCanMaterializeArtifactsAndReferences() throws {
        let reply = envelope(#"""
            {"kind":"markdown","text":"First"},
            {"kind":"chart","fallback":"20, 30 min","source":"R1","payload":{"kind":"line"}},
            {"kind":"canvas","source":"R2","fallback":"Adjust n","payload":{"script":"return {state}"}},
            {"kind":"file","fallback":"Practice data","source":"R2"},
            {"kind":"citation","fallback":"Data","source":"R1"},
            {"kind":"code","text":"diff --git a b","payload":{"language":"diff"}}
            """#)
        let parsed = PresentationProposal.parse(reply.replacingOccurrences(of: "\n", with: "\r\n"), offer: offer)
        #expect(parsed.text == "Two days of practice.")
        #expect(!parsed.isPlainAnswer)
        let closed = try #require(parsed.materialize())
        #expect(closed.blocks.map(\.kind) == ["markdown", "fallback", "fallback", "fallback", "fallback", "code"])
        #expect(closed.blocks.last?.payload?["language"] == .string("diff"))
        #expect(closed.blocks.allSatisfy { $0.artifact == nil })
        #expect(!String(decoding: try JSONEncoder().encode(closed), as: UTF8.self).contains("return {state}"))
        let ref = ArtifactRef(id: UUID(), revision: 1)
        var attempts = [String]()
        let projection = parsed.materialize { block in
            attempts.append(block.kind)
            if block.kind == "chart", block.source == "R1" {
                return .init(id: block.id, kind: "chart", fallback: "Verified", artifact: ref)
            }
            if block.kind == "file" {
                return .init(id: "incorrect", kind: block.kind, fallback: "Wrong identity", artifact: ref)
            }
            return .init(id: block.id, kind: "command", fallback: "Wrong kind")
        }
        #expect(projection?.blocks.map(\.id) == ["b1", "b2", "b3", "b4", "b5", "b6"])
        #expect(projection?.blocks.compactMap(\.artifact) == [ref])
        #expect(projection?.blocks.map(\.kind) == ["markdown", "chart", "fallback", "fallback", "fallback", "code"])
        #expect(attempts == ["chart", "canvas", "file", "citation"])
    }

    @Test func cannotRemoveTheSourceFromAnAuthorizedCanvas() {
        let block = #"{"kind":"canvas","fallback":"View totals","payload":{}}"#
        #expect(PresentationProposal.parse(envelope(block), offer: offer).blocks.first?.kind == "fallback")
        let example = PresentationOffer(kinds: ["canvas"])
        let plain = envelope(block).replacingOccurrences(of: offer.header, with: example.header)
        #expect(PresentationProposal.parse(plain, offer: example).blocks.first?.kind == "canvas")
    }

    @Test func canvasDraftExampleUsesOneCompleteSourceFreeWork() throws {
        let draft = PresentationOffer(kinds: ["canvas"])
        let example = try #require(draft.instruction.split(separator: "\n").first { $0.hasPrefix("{") })
        let repeated = draft.header + "\n" + example
        #expect(PresentationProposal.parse(repeated, offer: draft).blocks.isEmpty)
        let reply = repeated.replacingOccurrences(of: "Adjust the number to see its double.", with: "Adjust the number to see its triple.")
            .replacingOccurrences(of: "2*state.n", with: "3*state.n")
        let proposal = PresentationProposal.parse(String(reply), offer: draft)
        #expect(proposal.blocks.map(\.kind) == ["canvas"])
        #expect(proposal.blocks.first?.source == nil)
        let payload = try #require(proposal.blocks.first?.payload)
        let work = try CanvasWork.proposal(payload)
        #expect(work.controls.first?.id == "n")
        #expect(proposal.materialize()?.blocks.first?.kind == "fallback")
        let invalid = [
            reply.replacingOccurrences(of: "Adjust the number", with: "Adjust R1"),
            reply.replacingOccurrences(of: #""kind":"canvas""#, with: #""kind":"canvas","source":"R1""#),
            reply.replacingOccurrences(of: #""blocks":["#, with: #""blocks":[{"kind":"markdown","text":"extra"},"#)
        ]
        for text in invalid {
            let refused = PresentationProposal.parse(text, offer: draft)
            #expect(!refused.isPlainAnswer && refused.blocks.isEmpty)
        }
    }

    @Test func fakeActionsAndMalformedBlocksCannotReachResolver() throws {
        let response = envelope(#"""
            {"kind":"math","text":"x^2"},
            {"kind":"command","fallback":"OK","text":"echo forged"},
            {"kind":"tests","fallback":"Tests passed"},
            {"kind":"markdown","text":"Nope","id":"b1"},
            {"kind":"component","source":"R1","fallback":"Try it","operation":"delete"},
            {"kind":"chart","source":"stale","fallback":"Stale","payload":{}},
            {"kind":"file","fallback":"Get file","source":"R1","artifact":{"id":"forged"}},
            {"kind":"gallery","source":null,"fallback":"False"},
            {"kind":"table","payload":[],"fallback":"Invalid"},
            {"kind":"code","text":"x","payload":{"language":"html\n<script>"}},
            {"kind":"markdown","text":"Copy R1"},
            {"kind":"canvas","fallback":"Click","payload":{"script":"use R1"}},
            {"kind":"mermaid","text":"graph LR"}
            """#)
        let proposal = PresentationProposal.parse(response, offer: offer)
        var calls = 0
        let presentation = proposal.materialize { _ in calls += 1; return nil }
        let blocks = try #require(presentation?.blocks)
        #expect(calls == 0)
        #expect(blocks.count == 13)
        #expect(blocks.first?.kind == "math")
        #expect(blocks.last?.kind == "mermaid")
        #expect(blocks.dropFirst().dropLast().allSatisfy { $0.kind == "fallback" && $0.payload == nil })
    }

    @Test func plainSummaryNeverCopiesStructureOrLocationOnFailure() {
        let block = #"{"kind":"canvas","fallback":"<script>example</script>","payload":{"script":"private"}}"#
        for summary in ["<script>private</script>", "文件在/Users/test/private", "file:///secret", "R1", "{}", ""] {
            let result = PresentationProposal.parse(envelope(block, summary: summary), offer: offer)
            #expect(result.blocks.isEmpty)
            #expect(!result.text.contains("private"))
        }
        let rejected = PresentationProposal.parse(envelope(block), offer: offer)
        #expect(rejected.blocks.first?.kind == "fallback")
        #expect(rejected.blocks.first?.fallback.contains("script") == false)
        let zh = PresentationOffer(kinds: ["markdown"], chinese: true)
        #expect(PresentationProposal.parse(zh.header + "\n{", offer: zh).text.contains("重试"))
    }

    @Test func enforceStructuralLimitsBeforeResolution() {
        let block = #"{"kind":"markdown","text":"X"}"#
        let maximum = Array(repeating: block, count: MessagePresentationLimits.maxBlocks).joined(separator: ",")
        #expect(PresentationProposal.parse(envelope(maximum), offer: offer).blocks.count == 64)
        let deep = String(repeating: "[", count: 18) + "0" + String(repeating: "]", count: 18)
        let sample = envelope(block)
        let boundary = sample + String(repeating: " ", count: MessagePresentationLimits.maxBytes - sample.utf8.count)
        #expect(PresentationProposal.parse(boundary, offer: offer).blocks.count == 1)
        for malformed in [
            boundary + " ", envelope(maximum + "," + block), envelope(""), envelope(deep),
            envelope(#"{"kind":"markdown","text":"first","\u0074ext":"second"}"#),
            envelope(#"{"kind":"chart","payload":{"v":1e999},"fallback":"bad"}"#),
            envelope(#"{"kind":"chart","payload":{"v":1,"v":2},"fallback":"bad"}"#),
            envelope(block + ","), sample + " suffix", String(sample.dropLast()), sample + sample
        ] {
            let proposal = PresentationProposal.parse(malformed, offer: offer)
            #expect(proposal.blocks.isEmpty)
            #expect(!proposal.text.contains("blocks"))
        }
    }

    @Test func optionalExamplesDoNotConsumeOrdinaryDataOrStreamAnUnframedProposal() {
        let ordinary = PresentationOffer(kinds: ["markdown", "chart", "canvas"])
        for text in [#"{"quantity":42}"#, #"{"summary":"short data","count":3}"#, "print(\"hello\")"] {
            let parsed = PresentationProposal.parse(text, offer: ordinary)
            #expect(parsed.isPlainAnswer && parsed.text == text && parsed.blocks.isEmpty)
        }
        let bare = #"{"summary":"not confirmed","blocks":[{"kind":"canvas","payload":{"script":"secret"}}]}"#
        var filter = PresentationStreamFilter()
        for character in "\n" + bare {
            #expect(filter.append(String(character)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let rejected = PresentationProposal.parse(bare, offer: ordinary)
        #expect(!rejected.isPlainAnswer && rejected.blocks.isEmpty && !rejected.text.contains("secret"))
    }

    @Test func filterHoldsEveryMarkerSplitWithoutHoldingTheBody() {
        let item = envelope(#"{"kind":"canvas","fallback":"Example","payload":{"script":"private"}}"#)
        for index in item.indices {
            var filter = PresentationStreamFilter()
            let first = filter.append(String(item[..<index]))
            let second = filter.append(String(item[index...]))
            #expect(first.isEmpty && second.isEmpty)
            #expect(filter.append("remaining").isEmpty)
        }
        var filter = PresentationStreamFilter()
        let preamble = "🪄 中文 AIDES and AAIDE"
        let body = (preamble + item).map { filter.append(String($0)) }.joined()
        #expect(body == preamble)
        var retry = PresentationStreamFilter()
        #expect(retry.append("AIDE").isEmpty)
        #expect(retry.append("S is ready.") == "AIDES is ready.")
        #expect(retry.append("新对话") == "新对话")
        var malformed = PresentationStreamFilter()
        #expect(malformed.append("aides-pre").isEmpty)
        #expect(malformed.append("sentation/1 ignored").isEmpty)
    }
}

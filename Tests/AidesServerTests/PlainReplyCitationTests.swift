import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct PlainReplyCitationTests {
    let offer = PresentationOffer(kinds: ["markdown", "citation"], sources: ["R1", "R2"])

    @Test func literalLabelsAreNeitherRemovedNorBound() {
        for raw in ["Found R1 [R2].", "核对 R1 的状态。[R1]", "No change. [R1][R2]", "R1", "  R1 R2\n"] {
            let parsed = PresentationProposal.parse(raw, offer: offer)
            #expect(parsed.isPlainAnswer && parsed.blocks.isEmpty)
            #expect(parsed.text.utf8.elementsEqual(raw.utf8))
            #expect(parsed.materialize() == nil)
        }
    }

    @Test func longOrUnclosedSyntaxDoesNotRestartTheScan() {
        let many = "Yes." + String(repeating: " [R1]", count: 12_000)
        #expect(PresentationProposal.parse(many, offer: offer).text == many)
        let nested = "Keep " + String(repeating: "[", count: 60_000) + "an example. [R1]"
        #expect(PresentationProposal.parse(nested, offer: offer).text == nested)
    }

    @Test func literalsAndLinksStayByteExact() {
        for raw in [
            "[] [r1] [R0] [R01] [R-1] [R3] [R12] [R1x] [R1.5] [R1, R3] [R1",
            "`Use R1. [R1]` and ```[R1]```", "    print R1. [R1]", "~~~swift\nValue. [R1]\n~~~",
            "````text\n```\nResult. [R1]\n````", "```\nResult. [R1]",
            #"\[R1\] and \\[R2]"#, "See [R1](https://example.test/R1) or ![R2](image).",
            "See [title][R1], [R1][target], [R1][]", "See [R1].\n\n[r1]: https://example.test/",
            "See [a result. [R1] here](https://example.test/R1)", "See https://example.test/a.[R1]",
            "$R1 + a [R1]. b$", "$$\nValue [R1]\n$$", #"\(a [R1]. b\)"#, "\\[\nValue [R1]\n\\]",
            "Cost $5. Compare $P [R1], Q$.", "> Read [R1].\n>\n> [R1]: https://example.test",
            "```py\ns = '```'\n# evidence [R1]\n```",
            "R1 + R2 = 5. A = [R1] + [R2]", "Keep R1.md and R1.5 and CAR1.",
            "array[R1] = [R1] + [R2]", "Keep “R1” and ‘[R1]’.", "Literal []", "[R1]"
        ] {
            let answer = PresentationProposal.parse(raw, offer: offer)
            #expect(answer.text.utf8.elementsEqual(raw.utf8), "\(raw)")
            #expect(answer.materialize() == nil)
        }
        let math = PresentationOffer(kinds: ["markdown", "citation", "math", "code"], sources: ["R1"])
        let link = "$R1=3$ [R1](https://example.test/R1)"
        #expect(PresentationProposal.parse(link + ". [R1]", offer: math).text == link + ". [R1]")
    }
}

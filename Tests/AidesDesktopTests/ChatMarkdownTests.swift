import Foundation
import Testing
@testable import AidesDesktop

struct ChatMarkdownTests {
    private func blocks(_ source: String) -> [ChatMarkdownDocument.Block] {
        ChatMarkdownDocument(source).sections.compactMap {
            if case .block(let block) = $0 { return block }
            return nil
        }
    }

    @Test func mixedNativeReadingOrderAndParagraphIntents() throws {
        let source = """
        # Overview
        ### 第三层

        **bold** *em* ~~gone~~ `inline` \\*literal\\*
        soft  \u{20}
        hard

        > Quoted
        >
        > > Nested

        ---

        | A | B |
        | :- | -: |
        | 1 | `x` |
        """
        let content = blocks(source)
        try #require(content.count == 6)
        #expect(content[0].kind == .header(level: 1))
        #expect(content[1].kind == .header(level: 3))
        #expect(String(content[2].text.characters) == "bold em gone inline *literal* soft\nhard")
        let styles = content[2].text.runs.compactMap(\.inlinePresentationIntent)
        for intent in [InlinePresentationIntent.stronglyEmphasized, .emphasized, .strikethrough, .code, .softBreak, .lineBreak] {
            #expect(styles.contains { $0.contains(intent) })
        }
        #expect(content[3].quoteDepth == 1 && content[4].quoteDepth == 2)
        #expect(content[5].kind == .thematicBreak)
        guard case .table(let table) = ChatMarkdownDocument(source).sections.last else {
            Issue.record("missing table")
            return
        }
        #expect(table.columns.count == 2)
        #expect(table.rows.map(\.isHeader) == [true, false])
        let value = try #require(table.rows.last?.cells[1])
        #expect(value.runs.first?.inlinePresentationIntent?.contains(.code) == true)
    }

    @Test func readOnlyTaskMarkersRespectEscapesAndNestedLists() {
        let content = blocks("""
        1. First
           - [ ] **todo**
           - [x] done
           - [X] checked
           - \\[x] literal
           - `[x]` example
        2. Last
        """)
        #expect(content.map(\.listDepth) == [1, 2, 2, 2, 2, 2, 1])
        #expect(content.map(\.checked) == [nil, false, true, true, nil, nil, nil])
        #expect(content.map { String($0.text.characters) } == ["First", "todo", "done", "checked", "[x] literal", "[x] example", "Last"])
        #expect(content.first?.listMarker == "1." && content.last?.listMarker == "2.")
    }

    @Test func escapedBracketsAndUnfinishedMathBeforeOtherFormulas() {
        let content = blocks(#"""
        - \[X] literal
        - \[ ] blank
        - \[注] text
        - \(note) and \(x+1\)

        \[a+b\]

        \(f(x)

        \[a[b]
        """#)
        let spans = content.flatMap { block in
            block.text.runs.filter { $0[ChatMathSpan.self] != nil }.map { String(block.text[$0.range].characters) }
        }
        #expect(content.allSatisfy { $0.checked == nil })
        #expect(content.map { String($0.text.characters) } == [
            "[X] literal", "[ ] blank", "[注] text", #"(note) and \(x+1\)"#, #"\[a+b\]"#, #"\(f(x)"#, #"\[a[b]"#
        ])
        #expect(spans == [#"\(x+1\)"#, #"\[a+b\]"#])
    }

    @Test func linksAndImagesAreOnlyPassiveSources() {
        let source = """
        [ok](https://example.org/) [mail](mailto:test@example.org)
        [blocked](file:///tmp/no) [blocked](javascript:alert%281%29)
        ![map](https://example.net/pic) ![](https://example.net/second)
        ![blocked](file:///tmp/no.png)

        <script>alert(1)</script>
        """
        let content = blocks(source)
        let links = content.flatMap { $0.text.runs.compactMap(\.link) }
        #expect(links.map(\.scheme) == ["https", "mailto", "https", "https"])
        #expect(content.allSatisfy { $0.text.runs.allSatisfy { $0.imageURL == nil } })
        #expect(content.contains { String($0.text.characters).contains("map (example.net)") })
        #expect(content.contains { String($0.text.characters).contains("<script>alert(1)</script>") })
    }

    @Test func codePreservesIndentationLineEndingsAndTeachingDiff() throws {
        let original = "\tprint(\"中文\")  \r\n    x = 1\r\n"
        let content = blocks("```python\r\n" + original + "```\r\n\r\n~~~diff\n- a\n+ b\n~~~")
        try #require(content.count == 2)
        #expect(content[0].kind == .codeBlock(languageHint: "python"))
        #expect(String(content[0].text.characters).utf8.elementsEqual(original.utf8))
        #expect(content[1].kind == .codeBlock(languageHint: "diff"))
        #expect(String(content[1].text.characters) == "- a\n+ b\n")
    }

    @Test func formulasDoNotRewriteCodeOrTaskMarkers() throws {
        let content = blocks("Compute $x_1$\n\n- [x] read `$x_1$`\n\n```shell\necho $x_1$\n```")
        try #require(content.count == 3)
        #expect(content[0].text.runs.contains { $0[ChatMathSpan.self] != nil })
        #expect(content[1].checked == true)
        #expect(content[1].text.runs.allSatisfy { $0[ChatMathSpan.self] == nil })
        #expect(String(content[2].text.characters) == "echo $x_1$\n")
        #expect(content[2].text.runs.allSatisfy { $0[ChatMathSpan.self] == nil })
    }

    @Test func listWidthsAccountForFutureSiblingsAndContinuationBlocks() throws {
        let content = blocks("""
        99. 中文

            > 注意

            - [ ] next
            - plain
        100. 最后
        """)
        try #require(content.count == 5)
        #expect(content.first?.listMarker == "99.")
        #expect(content.last?.listMarker == "100.")
        #expect(content.allSatisfy { $0.ancestors.first == .ordered(digits: 3) })
        #expect(content[1].ancestors == [.ordered(digits: 3), .quote])
        #expect(content[1].listMarker == nil)
        #expect(content[2].ancestors == [.ordered(digits: 3), .tasks])
        #expect(content[2].ancestors == content[3].ancestors)
    }

    @Test func tableColumnDeclarationsAreDistinctFromImplicitLeftAlignment() throws {
        let document = ChatMarkdownDocument("""
        Prefix

        | 中文 | B | C | D |
        | --- | :--- | :---: | ---: |
        | 10 | 2 | 3 | 4 |
        """)
        guard case .table(let table) = document.sections.last else {
            Issue.record("missing table")
            return
        }
        #expect(table.columnsWasAligned == [1, 2, 3])
    }

    @Test func footnotesStayInTheDocumentAndReturnToTheTappedParagraph() throws {
        let source = #"""
        first[^注]

        second[^注] and [^none] and \[^注] and `[^注]`
        [spoof](aides-footnote://read/x) [`code`](https://example.org)

        [^注]: single

        ```
        [^注]: fenced
        ```
        """#
        let document = ChatMarkdownDocument(source)
        let index = ChatMarkdownNoteIndex(document.sections)
        let body = blocks(source)
        try #require(body.count == 4)
        let links = body.flatMap { $0.text.runs.compactMap(\.link) }
        #expect(links.compactMap { $0.host } == ["read", "read", "back"])
        let read = try #require(links.first)
        let back = try #require(links.last)
        #expect(index.target(for: read, returningTo: [:]) == 2)
        #expect(index.target(for: back, returningTo: ["注": 1]) == 1)
        #expect(String(body[2].text.characters) == "[^注]: single")
        #expect(String(body[3].text.characters) == "[^注]: fenced\n")
    }
}

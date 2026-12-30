import Foundation
import Testing
@testable import AidesServer

struct PublicWebTextTests {
    private func article(_ html: String) throws -> PublicWebText.Article {
        try PublicWebText.extract(Data(html.utf8), contentType: "Text/HTML; charset=\"UTF-8\"")
    }

    @Test func readableTextKeepsStructureAndIgnoresPageCode() throws {
        let result = try article("""
            <!DOCTYPE html><html><head>
            <title>样例 &amp; test</title><style>h1 { color: red }</style>
            <link rel='stylesheet' href='https://static.example.test/template.css'>
            </head><body><nav><ul><li>menu</li></ul></nav>
            <article><header><h1>公<b>告</b></h1></header>
            <p>1 &lt; 2，A&nbsp; &amp; B &#x1F315; &#20013;&#25991;。</p>
            <script data-key=">">if (a < b) { document.write("bad") }</SCRIPT>
            <!-- <p>comment</p> --> <p>收入<br>支出</p>
            <table><tr><th>记录</th><th>金额</th></tr><tr><td>甲</td><td>42</td></tr></table>
            </article><footer>footer</footer></body></html>
            """)
        #expect(result.title == "样例 & test")
        #expect(result.text == "公告\n1 < 2，A & B 🌕 中文。\n收入\n支出\n记录 金额\n甲 42")
    }

    @Test func hiddenSubtreesCannotEndEarlyAtNestedTagsOrScriptText() throws {
        let result = try article("""
            <div hidden>outer<div>inner</div><script>let fake = '</div>';</script>still hidden</div>
            <div aria-hidden = 'TRUE'>screen</div><p style='display: none !important'>style</p>
            <div style="visibility : hidden">invisible</div><div role=navigation>links</div>
            <div class="notice hidden">hidden</div><div class="d-none">hidden</div>
            <noscript>install</noscript><form>login</form><iframe src="https://frame.example.test/">frame</iframe>
            <template>ignored</template><svg><title>ignored title</title></svg>
            <h1>A <em>heading</em></h1><p data-hidden='yes' title='a > b'>body</p>
            """)
        #expect(result.title == "A heading")
        #expect(result.text == "A heading\nbody")
    }

    @Test func searchSnippetsAreSingleLineAndEntitiesExpandOnce() {
        let html = "A <b>result</b> <script>leak</script><br>1 < 2 &amp;lt; &laquo;中&raquo; &#39;x&#39; &unknown;"
        #expect(PublicWebText.plain(html) == "A result 1 < 2 &lt; «中» 'x' &unknown;")
        #expect(PublicWebText.plain("<script>nothing").isEmpty)
        #expect(PublicWebText.plain("&#x110000; &#xD800; &bogus;") == "&#x110000; &#xD800; &bogus;")
    }

    @Test func xhtmlAndRawTextRespectTheirOwnBoundaries() throws {
        let html = "<?xml version='1.0'?><html><head><title>A < B</title></head><body><script src='a'/><p>before<br/>after</p></body></html>"
        let result = try PublicWebText.extract(Data(html.utf8), contentType: "application/xhtml+xml")
        #expect(result.title == "A < B")
        #expect(result.text == "before\nafter")
        let plain = "    sample <b>literal</b> &amp;\r\n\r\n  # text"
        for type in ["text/plain", "text/markdown; charset=utf-8"] {
            let result = try PublicWebText.extract(Data(plain.utf8), contentType: type)
            #expect(result.title.isEmpty)
            #expect(result.text == "    sample <b>literal</b> &amp;\n\n  # text")
        }
    }

    @Test func honorsEncodingAndHeaderPrecedence() throws {
        let gb = Data([0xd6, 0xd0, 0xce, 0xc4])
        for type in ["text/plain; charset=gbk", "text/html; charset=gb2312"] {
            #expect(try PublicWebText.extract(gb, contentType: type).text == "中文")
        }
        let page = Data("<meta charset='gb18030'><p>".utf8) + gb + Data("</p>".utf8)
        #expect(try PublicWebText.extract(page, contentType: "text/html").text == "中文")
        #expect(try article("<meta charset=windows-1252><p>中文</p>").text == "中文")
        let western = Data([0x93, 0x78, 0x94])
        #expect(try PublicWebText.extract(western, contentType: "text/plain; charset=windows-1252").text == "“x”")
        let bom = Data([0xff, 0xfe, 0x2d, 0x4e])
        #expect(try PublicWebText.extract(bom, contentType: "text/plain").text == "中")
    }

    @Test func pageWordingDoesNotDecideAccess() throws {
        for (title, text) in [
            ("安全验证", "Checking your browser is the heading of this section."),
            ("Just a moment...", "Verify you are human to proceed"),
            ("Access denied", "请完成人机验证"),
            ("Dictionary", "Loading..."),
            ("词条", "加载中…")
        ] {
            let page = try article("<title>\(title)</title><div>\(text)</div>")
            #expect(page.title == title && page.text == text)
        }
        #expect(try article("<h1>Browser guide</h1><p>How to verify you are human</p>").title == "Browser guide")
    }

    @Test func metadataOrInteractiveControlsAloneSupplyNoReadableBody() {
        for value in ["", " \t", "<title>Just a moment...</title>", "<p hidden>missing</p>",
                      "<title>metadata only</title><script>load()</script>",
                      "<form action='/check'>Verify you are human<input type=submit></form>",
                      "<iframe src='/verify'>fallback</iframe><noscript>enable scripting</noscript>"] {
            #expect(throws: WebAccessError.unavailable) { try article(value) }
        }
    }

    @Test func rejectsHostileDeclarationsBrokenEncodingAndOversizeBodies() {
        let xxe = "<!DOCTYPE html [<!ENTITY remote SYSTEM 'https://example.test/never'>]><p>&remote;</p>"
        #expect(throws: WebAccessError.unsupported) { try article(xxe) }
        for data in [Data([0xf0, 0x80]), Data([0, 0, 0]), Data("%PDF-1.4".utf8)] {
            #expect(throws: WebAccessError.unsupported) { try PublicWebText.extract(data, contentType: "text/html") }
        }
        for type in ["", "image/svg+xml", "application/pdf", "text/htmlx", "text/plain; charset=utf-7"] {
            #expect(throws: WebAccessError.unsupported) { try PublicWebText.extract(Data("x".utf8), contentType: type) }
        }
        #expect(throws: WebAccessError.tooLarge) {
            try PublicWebText.extract(Data(repeating: 65, count: 2_097_153), contentType: "text/plain")
        }
    }

    @Test func deeplyNestedAndBrokenRawMarkupCannotEscape() throws {
        let nested = String(repeating: "<div>", count: 3000) + "secret" + String(repeating: "</div>", count: 3000)
        let raw = String(repeating: "<! </scripted> ", count: 4000)
        let result = try article("<div hidden>\(nested)hidden</div><script>\(raw)</script><p>visible</p>")
        #expect(result.text == "visible")
        #expect(throws: WebAccessError.unavailable) { try article("<div title='open>broken") }
    }
}

import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatCodeSyntaxTests {
    @Test func nativeTokensPreserveOriginalText() {
        for (language, source, expected) in [
            ("Swift linenums", "\tlet cost = 9 // 中文", ["let", "9", "// 中文"]),
            ("python", "def greet(): return '☀' # abc", ["def", "greet", "return", "'☀'", "# abc"]),
            ("js", "const s = `hi`", ["const", "`hi`"]),
            ("tsx", "interface Example {}", ["interface", "Example"]),
            ("bash", "echo $USER", ["echo", "$USER"]),
            ("sql", "select * FROM items", ["select", "FROM"]),
            ("json", "{\"data\":42}", ["\"data\"", "42"]),
            ("yml", "user-name: true", ["user-name", "true"]),
            ("html", "<p title='ok'>Hi</p>", ["<p", "title", "'ok'", "</p"]),
            ("css", ".foo { color: #fff }", [".foo", "color", "#fff"]),
            ("diff", "+new\n-old", ["+new", "-old"]),
            ("text", "print('…')", []), ("unknown", "\tlet x = 2", [])
        ] {
            for dark in [false, true] {
                let text = source + "\r\n"
                let result = ChatCodeSyntax(language).highlighted(text, dark: dark, contrast: !dark)
                #expect(String(result.characters).utf8.elementsEqual(text.utf8))
                let tokens = result.runs.filter { $0.swiftUI.foregroundColor != nil }
                #expect(tokens.map { String(result[$0.range].characters) } == expected, "\(language)")
            }
        }
    }

    @Test func budgetsLimitStyleAndNeverRemoveSource() {
        let text = String(repeating: "let x = 1; ", count: 5_000)
        let value = ChatCodeSyntax.swift.highlighted(text, dark: true, contrast: true)
        #expect(String(value.characters) == text)
        #expect(value.runs.filter { $0.swiftUI.foregroundColor != nil }.count == 4_096)
        let oversized = String(repeating: text, count: 3)
        #expect(ChatCodeSyntax.swift.highlighted(oversized, dark: false, contrast: false) == AttributedString(oversized))
    }
}

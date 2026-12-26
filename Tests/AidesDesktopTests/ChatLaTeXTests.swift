import Foundation
import Testing
@testable import AidesDesktop

struct ChatLaTeXTests {
    @Test func closedGrammar() {
        for value in [#"\input{secret}"#, #"\includegraphics{file}"#, #"\href{http://example.org}{click}"#,
                      #"\newcommand{\x}{\x\x}"#, #"\def\a{\a}"#, #"\write18{ls}"#, #"\url{file:///}"#,
                      #"\text{\input}"#, #"\begin{array}x\end{array}"#, #"\begin{bmatrix}a&b\end{matrix}"#,
                      #"\frac{a}"#, #"$x"#, "X_2_3", "^3", "x}", "", String(repeating: "x", count: 769),
                      String(repeating: #"\sqrt"#, count: 20) + "x", String(repeating: " ", count: 4097) + "1",
                      String(repeating: "{", count: 100) + "x" + String(repeating: "}", count: 100)] {
            #expect(ChatLaTeX(value) == nil)
        }
        #expect(ChatLaTeX(#"\[ \frac{1}{2} \]"#)?.alternative == "(1) / (2)")
        #expect(ChatLaTeX(#"\sqrt{x_i^2}"#)?.alternative == "√(x_(i)^(2))")
        #expect(ChatLaTeX(#"\sum_{i=1}^n x_i"#)?.alternative == "∑_(i = 1)^(n)x_(i)")
        #expect(ChatLaTeX(#"\int_0^1 x^2\,dx"#)?.alternative == "∫_(0)^(1)x^(2) dx")
        #expect(ChatLaTeX(#"\begin{bmatrix}1&2\\3&4\end{bmatrix}"#)?.alternative == "1, 2\n3, 4")
        #expect(ChatLaTeX(#"\begin{aligned}y&=x\\x&=2\end{aligned}"#)?.alternative == "y = x\nx = 2")
    }

    @Test func protectMarkdown() throws {
        let raw = #"""
        Price $12.50–$19 or $8 and $9. Escaped \$x\$ and `$code$`. $x_i^2$, \(\frac{1}{2}\).
        [link](https://example.org/$raw$) ![$image$](https://example.org/$file$)
        ```tex
        $a$ and \[b\]
        ```
        ~~~swift
        let amount = "$45"
        ~~~

        $$
        \begin{aligned}
        x&=1\\
        y&=2
        \end{aligned}
        $$

        An unclosed $x + 100
        And an unfinished \(x+y
        """#
        let math = ChatMathMarkdown(raw)
        let restored = math.restore(try AttributedString(markdown: math.markdown))
        let spans = restored.runs.filter { $0[ChatMathSpan.self] != nil }
        #expect(spans.count == 3)
        #expect(spans.map { $0[ChatMathSpan.self]?.display } == [false, false, true])
        #expect(spans.map { String(restored[$0.range].characters) }.prefix(2) == ["$x_i^2$", #"\(\frac{1}{2}\)"#])
        let text = String(restored.characters)
        #expect(text.contains(#"$a$ and \[b\]"#))
        #expect(text.contains(#"x&=1\\"#))
        #expect(text.contains("$12.50–$19"))
        #expect(text.contains("An unclosed $x + 100"))
        #expect(text.contains(#"And an unfinished \(x+y"#))
        #expect(!text.contains("AIDES"))
        #expect(restored.runs.contains { $0.link?.absoluteString == "https://example.org/$raw$" })
    }
}

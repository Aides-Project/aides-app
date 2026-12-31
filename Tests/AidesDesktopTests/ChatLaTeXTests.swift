import Foundation
import Testing
@testable import AidesDesktop

struct ChatLaTeXTests {
    @Test func readingSampleViaBothEntrypoints() throws {
        for source in [
            #"\bar{x} = \frac{1}{7}\,\sum_{i=1}^{7} x_i = \frac{280}{7} = 40"#,
            #"\sigma = \sqrt{\frac{1}{7}\,\sum\limits_{i=1}^{7}(x_i-\bar{x})^2} \approx 15.12"#,
            #"\hat{v} = \frac{\vec{v}}{\lVert\vec{v}\rVert}"#,
            #"\int_0^1 x^2\,\mathrm{d}x = \frac{1}{3}"#,
            #"\lim_{x\to 0}\frac{\sin x}{x}=1"#,
            #"I_2 = \begin{pmatrix}1&0\\0&1\end{pmatrix}"#,
            #"|x| = \begin{cases}x,&x\ge 0\\-x,&x<0\end{cases}"#,
            #"\overline{x} = \frac{\displaystyle\sum\limits_{i=1}^{7}x_i}{7}"#,
            #"\sqrt{\sqrt{\frac{a}{b}}}"#
        ] {
            let expression = try #require(ChatLaTeX(source))
            for original in ["$$\(source)$$", "\\[\(source)\\]"] {
                let math = ChatMathMarkdown(original)
                let restored = math.restore(try AttributedString(markdown: math.markdown))
                let span = try #require(restored.runs.first)
                #expect(span[ChatMathSpan.self]?.display == true)
                #expect(String(restored.characters) == original)
                #expect(ChatLaTeX(String(restored[span.range].characters)) == expression)
            }
        }
        let minutes = [25, 40, 55, 20, 30, 65, 45]
        let total = minutes.reduce(0, +)
        let mean = total / minutes.count
        let squares = minutes.map { ($0 - mean) * ($0 - mean) }.reduce(0, +)
        #expect(total == 280 && mean == 40 && squares == 1600)
        #expect((sqrt(Double(squares) / Double(minutes.count)) * 100).rounded() == 1512)
    }

    @Test func accentsAndPairedDelimiters() throws {
        let x = ChatLaTeX.token("x", .variable)
        #expect(ChatLaTeX(#"\bar x"#) == .row([.accent(.bar, x)]))
        #expect(ChatLaTeX(#"\bar{x}_i^2"#) == .row([
            .scripts(.accent(.bar, .row([x])), lower: .token("i", .variable), upper: .token("2", .text))
        ]))
        #expect(ChatLaTeX(#"\overline{AB}"#) == .row([
            .accent(.overline, .row([.token("A", .variable), .token("B", .variable)]))
        ]))
        let norm = try #require(ChatLaTeX(#"\lVert\vec{v}\rVert"#))
        #expect(norm == .row([.delimited("‖", .row([.accent(.vec, .row([.token("v", .variable)]))]), "‖")]))
        for syntax in [#"\|\vec{v}\|"#, #"\left\|\vec{v}\right\|"#, #"\left\lVert\vec{v}\right\rVert"#] {
            #expect(ChatLaTeX(syntax) == norm)
        }
        #expect(ChatLaTeX(#"|x|"#) == .row([.delimited("|", .row([x]), "|")]))
        #expect(ChatLaTeX(#"\left.|x|\right)"#)?.alternative == "|x|)")
        #expect(ChatLaTeX("-x-x") == .row([.token("−", .text), x, .token("−", .binary), x]))
        #expect(ChatLaTeX(#"\sin x\,\mathrm{d}x"#) == .row([.token("sin", .text), x, .space, .token("d", .text), x]))
    }

    @Test func localizedStylesAndLimits() {
        let one = ChatLaTeX.token("1", .text)
        let n = ChatLaTeX.token("n", .variable)
        let sum = ChatLaTeX.token("∑", .large)
        let fraction = ChatLaTeX.fraction(.row([one]), .row([n]))
        #expect(ChatLaTeX(#"\dfrac{1}{n}\tfrac{1}{n}\frac{1}{n}"#) == .row([
            .styled(display: true, fraction), .styled(display: false, fraction), fraction
        ]))
        let forced = ChatLaTeX.scripts(.limits(true, sum), lower: one, upper: n)
        #expect(ChatLaTeX(#"\frac{\displaystyle\sum\limits_1^n n}{\sum_1^n}"#) == .row([
            .fraction(.row([.styled(display: true, .row([forced, n]))]),
                      .row([.scripts(sum, lower: one, upper: n)]))
        ]))
        #expect(ChatLaTeX(#"\sum\nolimits_1^n"#) == .row([.scripts(.limits(false, sum), lower: one, upper: n)]))
        for op in [#"\prod"#, #"\lim"#, #"\int"#] {
            #expect(ChatLaTeX(op + #"\limits_0^1"#) != nil)
        }
    }

    @Test func semanticSpeech() throws {
        let expression = try #require(ChatLaTeX(#"\bar x=\frac{\sum\limits_1^n\|\vec{v}\|}{|x|}"#))
        let en = expression.spoken(language: .english)
        let zh = expression.spoken(language: .simplifiedChinese)
        for word in ["mean", "numerator", "lower limit", "upper limit", "norm", "vector", "denominator", "absolute value"] {
            #expect(en.contains(word))
        }
        for word in ["均值", "分子", "下限", "上限", "范数", "向量", "分母", "绝对值"] {
            #expect(zh.contains(word))
        }
    }

    @Test func spokenTemplatesPreserveLiteralsAndFormulaStructure() throws {
        let fraction = try #require(ChatLaTeX(#"\frac{\text{[[2]] 50%}}{\text{math.plus}}"#))
        #expect(fraction.spoken(language: .english) == "fraction, numerator [[2]] 50%, denominator math.plus, end fraction")
        #expect(fraction.spoken(language: .simplifiedChinese) == "分式，分子 [[2]] 50%，分母 math.plus，分式结束")
        #expect(fraction.alternative == "([[2]] 50%) / (math.plus)")

        let matrix = try #require(ChatLaTeX(#"\begin{matrix}a&b\\c&d\end{matrix}"#))
        #expect(matrix.spoken(language: .english) == "matrix a, b, next row c, d")
        #expect(matrix.spoken(language: .simplifiedChinese) == "矩阵 a, b；下一行 c, d")
        let signs = try #require(ChatLaTeX("-a-b"))
        #expect(signs.spoken(language: .english) == "negative a minus b")
        #expect(signs.spoken(language: .simplifiedChinese) == "负 a 减 b")
        let indices = try #require(ChatLaTeX("x_i^2"))
        #expect(indices.spoken(language: .english) == "x subscript i, superscript 2,")
        #expect(indices.spoken(language: .simplifiedChinese) == "x 下标 i, 上标 2,")
    }

    @Test func rejectsMalformedAndOverBudgetExpressions() {
        for source in [
            #"\bar"#, #"\vec{}"#, #"\overline{\input{file}}"#, #"\hat\unknown"#, #"\displaystyle"#,
            #"\sum\limits"#, #"\sum\nolimits\limits_i"#, #"x\limits_i"#, #"\sqrt[3]{8}"#,
            #"\left(x\right]"#, #"\left(x)"#, #"(x\right)"#, #"\left\|x\right|"#, #"\lVert x\rvert"#,
            #"|x"#, #"([x)]"#, #"x)"#, #"\|x|"#, #"\left(\frac12\rightward)"#,
            String(repeating: #"\displaystyle "#, count: 20) + "x",
            String(repeating: #"\bar "#, count: 20) + "x",
            String(repeating: "(", count: 20) + "x" + String(repeating: ")", count: 20),
            #"\begin{matrix}"# + String(repeating: "a&", count: 16) + #"b\end{matrix}"#,
            #"\begin{matrix}"# + String(repeating: #"a\\"#, count: 24) + #"b\end{matrix}"#
        ] {
            #expect(ChatLaTeX(source) == nil)
        }
    }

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

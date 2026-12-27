import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatReadingMetricsTests {
    @Test(arguments: [11, 16, 28], [10, 13, 26])
    func independentFontSizes(body: Int, code: Int) {
        let m = ChatReadingMetrics(DesktopTypography(code: code, content: body))
        let scale = CGFloat(body) / 16
        #expect(m.bodyLineHeight == 26 * scale)
        #expect(m.codeLineHeight == CGFloat(code) * 1.62)
        #expect(m.inlineCodeSize == CGFloat(body) * 0.88)
        #expect(m.inlineMathSize == CGFloat(body) * 1.08)
        #expect(m.displayMathSize == CGFloat(body) * 1.15)
        #expect(m.tableBodySize == 15 * scale)
        #expect(m.tableHeaderSize == 14.1 * scale)
        for (index, size) in [20, 18, 17, 16, 16, 15].enumerated() {
            #expect(m.headingSize(level: index + 1) == CGFloat(size) * scale)
            #expect(m.headingLineHeight(level: index + 1) == 1.42 * (CGFloat(size) * scale))
        }
        #expect(m.columnWidth == CGFloat(body) * 44)
        #expect(m.bubbleLineHeight == CGFloat(body) * 1.5)
        #expect(m.bubbleWidth(in: 320) == 288)
        #expect(m.bubbleWidth(in: .infinity) == m.columnWidth * 0.78)
    }

    @Test(arguments: [11, 16, 28])
    func singleSemanticGap(body: Int) {
        let m = ChatReadingMetrics(DesktopTypography(content: body))
        let list = ChatReadingRole.list(depth: 1)
        let nested = ChatReadingRole.list(depth: 2)
        let samples: [(ChatReadingRole?, ChatReadingRole?, CGFloat)] = [
            (nil, .heading(1), 0), (.heading(2), nil, 0),
            (.heading(2), .heading(1), 8), (.heading(3), .rich, 8),
            (.rich, .heading(3), 24), (.paragraph, .heading(4), 16),
            (.paragraph, list, 8), (list, list, 8), (list, nested, 6),
            (nested, nested, 4), (nested, list, 8), (list, .paragraph, 12),
            (.paragraph, .rich, 16), (.rich, .paragraph, 16), (.rich, .rich, 16),
            (.heading(2), .separator, 16), (.separator, .heading(1), 16),
            (.paragraph, .paragraph, 12)
        ]
        for (previous, next, expected) in samples {
            #expect(m.spacing(from: previous, to: next) == expected * m.scale)
        }
    }

    @MainActor @Test
    func mixedScriptLineHeight() {
        let m = ChatReadingMetrics(DesktopTypography())
        let font = NSFont.systemFont(ofSize: m.bodySize)
        let text = NSMutableAttributedString(string: "读 A 🍏", attributes: [.font: font])
        let plain = ChatReadingMetrics.naturalLineHeight(text: text)
        #expect(plain > 0)
        text.addAttribute(.font, value: NSFont.systemFont(ofSize: 44), range: NSRange(location: 2, length: 1))
        #expect(ChatReadingMetrics.naturalLineHeight(text: text) > plain)
        #expect(ChatReadingMetrics.extraLineSpacing(font: font, target: 1) == 0)
        #expect(ChatReadingMetrics.extraLineSpacing(font: font, target: m.bodyLineHeight) > 0)
    }

    @MainActor @Test(arguments: [11, 16, 28])
    func naturalBaselinesAcrossFallbackRuns(body: Int) {
        let m = ChatReadingMetrics(DesktopTypography(content: body))
        let spacing = ChatReadingMetrics.extraLineSpacing(font: .systemFont(ofSize: m.bodySize),
                                                          target: m.bodyLineHeight)
        func height(_ lines: Int) -> CGFloat {
            let sample = Array(repeating: "阅读 Read 🍏", count: lines).joined(separator: "\n")
            let view = Text(verbatim: sample).font(.system(size: m.bodySize))
                .lineSpacing(spacing).frame(width: 320).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: view).fittingSize.height
        }
        let step = (height(11) - height(1)) / 10
        #expect(abs(step - m.bodyLineHeight) <= 1)
    }

    @MainActor @Test
    func nativeBubbleRespondsToTheProposedColumn() {
        let m = ChatReadingMetrics(DesktopTypography())
        for width: CGFloat in [320, 450, 704] {
            // A square reports the width it was offered through its height.
            let question = ChatQuestionLayout(metrics: m) {
                Color.clear.aspectRatio(1, contentMode: .fit)
            }
            let host = NSHostingView(rootView: question.frame(width: width).fixedSize(horizontal: false, vertical: true))
            #expect(abs(host.fittingSize.height - m.bubbleWidth(in: width)) <= 1)
        }
        let short = ChatQuestionLayout(metrics: m) {
            Color.clear.frame(width: 16, height: 24).padding(.vertical, m.bubbleVerticalInset)
        }
        let host = NSHostingView(rootView: short.frame(width: 704).fixedSize(horizontal: false, vertical: true))
        #expect(abs(host.fittingSize.height - (24 + 2 * m.bubbleVerticalInset)) <= 1)
        #expect(m.columnWidth == 704)
        #expect(m.replyGap == 22.4)
        #expect(m.turnGap == 26)
        #expect(m.actionsGap == 7)
    }

    @MainActor @Test
    func nativeLayoutSkipsCollapsedAndEmptyBlocks() {
        let m = ChatReadingMetrics(DesktopTypography())
        for hidden in [true, false] {
            let stack = ChatReadingStack(metrics: m) {
                Color.clear.frame(height: 10)
                    .chatReadingEdges(first: .paragraph, last: .heading(2)).id(1)
                Color.clear.frame(height: 0)
                Color.clear.frame(height: 10)
                    .chatReadingEdges(first: hidden ? nil : .paragraph, last: hidden ? nil : .paragraph)
                Color.clear.frame(height: 10)
            }
            let host = NSHostingView(rootView: stack.frame(width: 320).fixedSize(horizontal: false, vertical: true))
            #expect(host.fittingSize.height == (hidden ? 28 : 54))
        }
    }
}

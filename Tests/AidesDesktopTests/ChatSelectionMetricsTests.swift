import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSelectionMetricsTests {
    @Test func actualTextKitLinesHonorIndependentBodyAndCodePreferences() {
        let measurement = ChatTextMeasurement()
        for (body, code) in [(11, 10), (16, 13), (28, 26)] {
            let metrics = ChatReadingMetrics(bodySize: CGFloat(body), codeSize: CGFloat(code))
            for isCode in [false, true] {
                let target = isCode ? metrics.codeLineHeight : metrics.bodyLineHeight
                let font: NSFont = isCode ? .monospacedSystemFont(ofSize: metrics.codeSize, weight: .regular)
                                           : .systemFont(ofSize: metrics.bodySize)
                let style = NSMutableParagraphStyle()
                style.minimumLineHeight = target
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
                measurement.set(NSAttributedString(string: "One\n汉字", attributes: attrs))
                let wide = measurement.measure(width: 400)
                #expect(abs(wide.height - target * 2) <= 1)
                measurement.set(NSAttributedString(string: String(repeating: "a", count: 20), attributes: attrs))
                let narrow = measurement.measure(width: 80)
                #expect(narrow.height > target)
                #expect(abs(measurement.measure(width: 400).height - target) <= 1)
                #expect(measurement.measure(width: 80) == narrow)
                if isCode {
                    let source = NSAttributedString(string: "One\r\n\r\n", attributes: attrs)
                    measurement.set(source, omitInsertionLine: true)
                    #expect(abs(measurement.measure(width: 400).height - target * 2) <= 1)
                    #expect(source.string.utf8.elementsEqual("One\r\n\r\n".utf8))
                }
            }
        }
    }
}

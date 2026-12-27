import AidesCore
import Testing
@testable import AidesDesktop

struct WidgetFaceModelTests {
    private let first = WidgetFaceRow(title: "Design review", value: "10:30–11:00", detail: "Studio B")

    @Test func defaultLimitsPreserveFreshDataAndUnitsInOrder() {
        let amount = WidgetFaceRow(title: "Net", value: "−12,345.67 USD")
        let source = [amount] + (1...8).map { WidgetFaceRow(title: "Item", value: String($0)) }
        for size in WidgetGridSize.allCases {
            let face = WidgetFaceModel(title: "Balance", size: size, rows: source)
            let limit = size == .small ? 1 : (size == .medium ? 3 : 6)
            #expect(face.rows == Array(source.prefix(limit)))
            #expect(face.state == .normal)
            #expect(face.message == nil)
            #expect(face.accessibilityLabel.contains("−12,345.67 USD"))
        }
    }

    @Test func lossOfAccessOrFreshnessDropsAllPreviousReadingsIncludingAccessibility() {
        for state in WidgetFaceState.allCases where state != .normal {
            for size in WidgetGridSize.allCases {
                let face = WidgetFaceModel(title: "Calendar", size: size, state: state, rows: [first],
                                           trend: [3, 7, 5], message: " ")
                #expect(face.message?.isEmpty == false)
                #expect(face.rows.isEmpty)
                #expect(face.trend.isEmpty)
                #expect(!face.accessibilityLabel.contains("Studio B"))
                #expect(!face.accessibilityLabel.contains("10:30"))
            }
        }
        let empty = WidgetFaceModel(title: "Calendar", size: .large)
        #expect(empty.state == .empty)
        #expect(empty.rows.isEmpty)
    }

    @Test func trendIsBoundedAndDoesNotBridgeDataGaps() {
        for points: [Double] in [[42], [1, .nan, 2], [1, .infinity], Array(repeating: 2, count: 49)] {
            let face = WidgetFaceModel(title: "Requests", size: .large, rows: [first], trend: points)
            #expect(face.trend.isEmpty)
        }
        let face = WidgetFaceModel(title: "Requests", size: .medium, rows: [first],
                                   trend: [1, 2, 0], message: "Limited data")
        #expect(face.trend == [1, 2, 0])
        #expect(face.accessibilityLabel.contains("Limited data"))
    }
}

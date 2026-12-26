import AidesCore
import SwiftUI

/// All series filters, marks, tables and exports refer to the same original
/// offsets. A filtered array index must never select a different observation.
@MainActor
struct ChatChartContext {
    let chart: ChatChart
    let visibleIndices: [Int]
    let selection: Binding<Int?>
    let zoom: Binding<Double>
    let resetID: Int
    let isExpanded: Bool
    let chinese: Bool
}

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
    let language: AppLanguage

    /// Keep the user-supplied point and series intact. When both are
    /// present the series disambiguates the name, including for VoiceOver.
    func pointName(_ label: String?, series: String?) -> String? {
        guard let label else { return series }
        guard let series, label != series else { return label }
        return L10n.text("\(label) (\(series))", id: "plot.pointAndSeries", language: language)
    }

    /// Format only the visible readout. Projected cells, CSV, axis coordinates
    /// and user labels retain their original values.
    func number(_ value: Double) -> String {
        if abs(value) >= 1e12 || (value != 0 && abs(value) < 0.0001) {
            return value.formatted(.number.locale(language.locale).grouping(.never)
                .precision(.significantDigits(1...17)).notation(.scientific))
        }
        return value.formatted(.number.locale(language.locale).grouping(.never).precision(.significantDigits(1...17)))
    }

    func joined(_ labels: [String]) -> String {
        guard let first = labels.first else { return "" }
        return labels.dropFirst().reduce(first) { left, right in
            L10n.text("\(left), \(right)", id: "plot.listPair", language: language)
        }
    }

    var axes: String? {
        func axis(_ symbol: String, _ name: String?) -> String? {
            guard let name else { return nil }
            return name.lowercased() == symbol ? name : "\(symbol) (\(name))"
        }
        let names = [axis("x", chart.xLabel), axis("y", chart.yLabel)].compactMap { $0 }
        return names.isEmpty ? nil : joined(names)
    }
}

/// Reconcile the same original row after a zoom, resize or filter. A manual
/// pan is deliberately not a focus change, so the user can still look around.
private struct ChartFocus: Equatable {
    let row: Int?
    let scale: Double
    let box: CGRect
    let indices: [Int]
    let resetID: Int
}

extension View {
    @MainActor func onChartFocus(_ context: ChatChartContext, box: CGRect, scale: Double,
                                 update: @escaping @MainActor (_ row: Int?, _ reset: Bool) -> Void) -> some View {
        let focus = ChartFocus(row: context.selection.wrappedValue, scale: min(8, max(1, scale)),
                               box: box, indices: context.visibleIndices, resetID: context.resetID)
        return onChange(of: focus, initial: true) { previous, current in
            let reset = previous.resetID != current.resetID || previous.indices != current.indices ||
                (previous.scale != current.scale && current.scale == 1)
            update(current.row, reset)
        }
    }
}

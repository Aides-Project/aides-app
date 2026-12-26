import AidesCore
import Foundation

/// Original offsets are stable even for duplicate labels and zero-size sectors.
struct ChatSharePlot {
    enum Fallback { case negative, zero, crowded }

    struct Row: Identifiable {
        let id: Int
        let label: String
        let value: Double
        let turns: Range<Double>
    }

    let rows: [Row]
    let total: Double
    let fallback: Fallback?
    let innerRadius: CGFloat
    static let legendLimit = 12

    init?(chart: ChatChart, visibleIndices: [Int]) {
        guard [.pie, .donut].contains(chart.kind), !visibleIndices.isEmpty else { return nil }
        var sum = 0.0, correction = 0.0
        var negative = false
        for index in visibleIndices {
            guard chart.points.indices.contains(index), let value = chart.points[index].y else { return nil }
            negative = negative || value < 0
            // Preserve small contributions in a signed total after cancellation.
            let next = sum + value
            correction += abs(sum) >= abs(value) ? (sum - next) + value : (value - next) + sum
            sum = next
        }
        let result = sum + correction
        total = result
        innerRadius = chart.kind == .donut ? 0.55 : 0
        let reason: Fallback? = negative ? .negative : result == 0 ? .zero :
            visibleIndices.count > Self.legendLimit ? .crowded : nil
        fallback = reason
        var upper = 0.0
        let last = visibleIndices.last { (chart.points[$0].y ?? 0) > 0 }
        rows = visibleIndices.compactMap { index in
            let point = chart.points[index]
            guard let label = point.label, let value = point.y else { return nil }
            let lower = upper
            if reason == nil && value > 0 { upper = index == last ? 1 : min(1, lower + value / result) }
            return Row(id: index, label: label, value: value, turns: lower..<upper)
        }
    }

    func adjacent(to selection: Int?, forward: Bool) -> Int? {
        guard let selection, let position = rows.firstIndex(where: { $0.id == selection }) else {
            return forward ? rows.first?.id : rows.last?.id
        }
        return rows[(position + (forward ? 1 : rows.count - 1)) % rows.count].id
    }

    /// Twelve o'clock is zero. Each boundary belongs to the next positive sector.
    func hit(_ point: CGPoint, size: CGSize) -> Int? {
        guard size.width > 0, size.height > 0, CGRect(origin: .zero, size: size).contains(point) else { return nil }
        if rows.count > Self.legendLimit {
            return rows[min(rows.count - 1, Int(point.x / size.width * CGFloat(rows.count)))].id
        }
        guard fallback == nil else { return nil }
        let radius = min(size.width, size.height) / 2
        let dx = point.x - size.width / 2, dy = point.y - size.height / 2
        let distance = hypot(dx, dy)
        guard distance <= radius, distance > radius * innerRadius else { return nil }
        let turns = atan2(dx, -dy) / (2 * .pi)
        let angle = turns < 0 ? turns + 1 : turns
        return rows.first { $0.turns.contains(angle) }?.id
    }
}

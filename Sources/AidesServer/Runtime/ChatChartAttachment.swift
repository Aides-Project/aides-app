import AidesCore
import Foundation

extension ReplyAttachment {
    /// The source resolver has a separate path. Missing, false or malformed
    /// sample flags must never turn inline model data into verified records.
    static func exampleChart(_ payload: ComponentJSON) -> ReplyAttachment? {
        guard !Task.isCancelled, payload["sample"] == .bool(true),
              let chart = try? ChatChart(payload), chart.sample,
              let data = try? JSONEncoder().encode(chart), data.count <= ArtifactFormat.chart.maximumBytes
        else { return nil }
        return ReplyAttachment(data: data, format: .chart, source: .generated)
    }
}

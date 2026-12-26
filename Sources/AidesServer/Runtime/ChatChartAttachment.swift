import AidesCore
import Foundation

extension ReplyAttachment {
    /// The source resolver has a separate path. Missing, false or malformed
    /// sample flags must never turn inline model data into verified records.
    static func exampleChart(_ payload: ComponentJSON) -> ReplyAttachment? {
        guard !Task.isCancelled, payload["sample"] == .bool(true),
              let chart = proposedChart(payload), chart.sample, !Task.isCancelled,
              let data = try? JSONEncoder().encode(chart), data.count <= ArtifactFormat.chart.maximumBytes
        else { return nil }
        return ReplyAttachment(data: data, format: .chart, source: .generated)
    }

    private static func proposedChart(_ payload: ComponentJSON) -> ChatChart? {
        guard var metadata = payload.objectValue else { return nil }
        guard let sampling = metadata.removeValue(forKey: "sampling") else { return try? ChatChart(payload) }
        guard metadata["points"] == nil, let name = metadata["kind"]?.stringValue,
              let kind = ChatChart.Kind(rawValue: name), kind == .function || kind == .parametric,
              let points = try? ChatFunctionSampler.points(kind: kind, sampling: sampling) else { return nil }
        return try? ChatChart(metadata: .object(metadata), points: points)
    }
}

import AidesCore
import Foundation

/// Every numerical representation is derived from the same complete,
/// digest-checked input. No prose, code or chart values from the provider
/// are allowed into the independently computed report.
struct WeeklyReply: Sendable {
    let request: WeeklyReplyRequest
    let identity: ChatSourceIdentity
    let source: ArtifactSource
    let table: VerifiedReplyTable
    let reading: VerifiedWeeklyReading
    let quotes: [MessageBlock]

    private var chinese: Bool { request.chinese }

    var plot: ReplyAttachment? {
        guard let shape = request.chart, let kind = ChatChart.Kind(rawValue: shape) else { return nil }
        let points = zip(reading.dates, reading.minutes).compactMap { day, minutes -> ChatChart.Point? in
            if minutes == nil, kind == .bar { return nil }
            return .init(label: day, y: minutes.map(Double.init))
        }
        let unit = chinese ? "分钟" : "min"
        let title = chinese ? "每日阅读时长" : "Daily reading time"
        guard let chart = try? ChatChart(kind: kind, title: title, unit: unit, xLabel: chinese ? "日期" : "Date",
                                         yLabel: unit, points: points),
              let data = try? JSONEncoder().encode(chart) else { return nil }
        return ReplyAttachment(data: data, format: .chart, source: source)
    }

    var download: ReplyAttachment? {
        guard request.download, let data = table.weeklyReport(chinese: chinese) else { return nil }
        return ReplyAttachment(data: data, format: .markdown, source: source)
    }

    var groupedSummary: MessageBlock? {
        guard request.details, let weekend = reading.weekend, reading.mean != nil else { return nil }
        let values = [(chinese ? "工作日" : "Weekdays", reading.total - weekend),
                      (chinese ? "周末" : "Weekend", weekend)]
        let columns = chinese ? "| 时段 | 分钟 |" : "| Period | Minutes |"
        let rows = values.map { "| \($0.0) | \($0.1) |" }
        let text = ([columns, "| --- | ---: |"] + rows).joined(separator: "\n")
        return identity.pin(.init(id: "groups", kind: "markdown", fallback: text, text: text))
    }

    var explanation: [MessageBlock] {
        var result = [MessageBlock]()
        guard let mean = reading.mean, let deviation = reading.standardDeviation else { return result }
        if request.formula {
            let average = #"\bar{x}=\frac{1}{7}\sum_{i=1}^{7} x_i=\frac{\#(reading.total)}{7}\approx \#(mean)"#
            let sigma = #"\sigma=\sqrt{\frac{1}{7}\sum_{i=1}^{7}(x_i-\bar{x})^2}\approx \#(deviation)"#
            for (id, expression) in [("mean", average), ("deviation", sigma)] {
                if let block = identity.pin(MessageBlock(id: id, kind: "math", fallback: expression, text: expression)) {
                    result.append(block)
                }
            }
        }
        if request.python {
            let values = reading.minutes.compactMap { $0 }.map { String($0) }.joined(separator: ", ")
            let example = """
            from statistics import mean, pstdev

            minutes = [\(values)]
            print(sum(minutes), mean(minutes), pstdev(minutes))
            """
            if let code = identity.pin(MessageBlock(id: "example", kind: "code", fallback: example, text: example,
                                                     payload: .object(["language": .string("python")]))) {
                result.append(code)
            }
        }
        if request.process {
            let flow = chinese
                ? "flowchart TD\nA[核对日期] --> B[按天统计分钟数]\nB --> C[计算均值和总体标准差]\nC --> D[生成周报]"
                : "flowchart TD\nA[Check dates] --> B[Group minutes by day]\nB --> C[Compute mean and population deviation]\nC --> D[Weekly report]"
            result.append(MessageBlock(id: "method", kind: "mermaid", fallback: flow, text: flow))
        }
        return result
    }
}

extension WeeklyReply {
    /// Only an actual quotation in the fitted passage may be displayed as
    /// such. Render its punctuation literally, never as a link or image.
    static func quote(in text: String, identity: ChatSourceIdentity) -> MessageBlock? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("> ") {
            let content = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard (1...1024).contains(content.utf8.count),
                  content.range(of: #"https?://|file:|javascript:|www\."#, options: [.caseInsensitive, .regularExpression]) == nil,
                  !content.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else { continue }
            var escaped = "> "
            for c in content {
                if ###"\!*_[]()#~<>|$"###.contains(c) || c == "`" { escaped.append("\\") }
                escaped.append(c)
            }
            return identity.pin(.init(id: "excerpt", kind: "markdown", fallback: content, text: escaped))
        }
        return nil
    }
}

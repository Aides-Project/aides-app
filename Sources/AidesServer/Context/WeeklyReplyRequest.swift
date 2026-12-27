import AidesCore
import Foundation

/// Direct requests for a weekly reading report with a selected document.
/// This selects a renderer only. It never approves files, scripts or tools.
struct WeeklyReplyRequest: Sendable {
    let chinese: Bool
    let download: Bool
    let chart: String?
    let details: Bool
    let formula: Bool
    let python: Bool
    let process: Bool
    let excerpt: Bool
    let forecast: Bool

    init?(_ question: String) {
        guard let text = PresentationSelection.intent(in: question) else { return nil }
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        guard has(#"阅读周报|读书周报|\b(?:weekly )?reading report\b|周报(?:文件|下载)|\bweekly (?:reading )?report file\b"#),
              !has(#"回顾|上次|之前|无需|请勿|禁止|别给|不需要|\b(?:last time|old report|previous report|without|no need|explain|did you|review only)\b"#),
              has(#"写|制作|做|附上|生成|给我|导出|下载|提供|\b(?:write|make|produce|prepare|create|build|generate|give|export|download|include|attach)\b"#)
        else { return nil }
        chinese = has(#"\p{Han}"#)
        download = has(#"周报文件|(?:可下载|下载|导出|附上).{0,12}周报|周报.{0,6}(?:下载|导出)|\b(?:downloadable|export|download|attach) (?:the |a )?(?:weekly )?(?:reading )?report\b|\bweekly (?:reading )?report file\b"#)
            && !has(#"\b(?:pdf|xlsx|docx|json|html|png|svg|pptx)\b"#)
        if has(#"折线图|趋势图|\b(?:line|trend) (?:chart|graph|plot)\b"#) { chart = "line" }
        else if has(#"柱状图|柱图|条形图|柱形图|\b(?:bar|column) (?:chart|graph|plot)\b"#) { chart = "bar" }
        else { chart = nil }
        details = has(#"逐日|明细|表格|\b(?:table|details|daily breakdown|filterable rows)\b"#)
        formula = has(#"均值|公式|标准差|\b(?:mean|standard deviation|formula|formulas)\b"#)
        python = has(#"\bpython\b"#) && has(#"示例|例子|代码|\b(?:sample|example|code)\b"#)
        process = has(#"流程图|\b(?:flowchart|flow diagram|mermaid)\b"#)
        excerpt = has(#"摘录|原文|摘抄|\b(?:excerpts?|quotes?)\b"#)
        forecast = has(#"试算|模拟下周|\b(?:simulate|simulation|forecast|try different|sliders?)\b"#)
    }

    var unavailable: String {
        chinese ? "无法核实本周阅读记录。请选择包含日期和阅读分钟数的一份完整 CSV。"
            : "I couldn’t verify the reading week. Select one complete CSV with dates and reading minutes."
    }

    func selection(sources: Set<String>) -> PresentationSelection {
        var kinds: Set<String> = ["markdown", "citation"]
        if chart != nil { kinds.insert("chart") }
        if details { kinds.insert("table") }
        if download { kinds.insert("file") }
        if formula { kinds.insert("math") }
        if python { kinds.insert("code") }
        if process { kinds.insert("mermaid") }
        return PresentationSelection(offer: PresentationOffer(kinds: kinds, sources: sources, chinese: chinese, expectsJSON: false),
            guidance: "Reply in ordinary text. The host checks the selected table, weekly statistics and requested displays separately. Do not supply source tokens, scripts, calculations, or claims of completion.")
    }
}

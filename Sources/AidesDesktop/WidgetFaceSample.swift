import AidesCore
import Foundation

extension WidgetFaceModel {
    /// Caller identity belongs to the gallery selection, never to this data
    /// projection. A third-party package cannot claim a different visual model
    /// by copying a component name or entry ID.
    static func sample(title: String, size: WidgetGridSize, component _: String, entry _: String,
                       template: ComponentJSON?, copy: ComponentCopy, state: WidgetFaceState = .normal,
                       message: String? = nil) -> Self {
        let preferences = copy.preferences ?? ComponentCopy.preferred
        let chinese = ComponentCopy.order(preferences).first { ["en", "zh-Hans"].contains($0) } == "zh-Hans"
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> Self {
            Self(title: title, size: size, state: state, message: message ?? state.caption(chinese: chinese))
        }
        guard state == .normal else { return status(state, message) }
        let page = template ?? .object([:])
        do {
            let declaration = try WidgetPresentation.parse(page)
            let rows: [WidgetFaceRow]
            if let declaration {
                try declaration.validate(locales: copy.tables)
                rows = declaration.rows.map {
                    WidgetFaceRow(title: copy.resolve($0.title), value: copy.resolve($0.value),
                                  detail: $0.detail.map { copy.resolve($0) })
                }
            } else {
                let kind: WidgetSampleKind
                if let projected = page["legacyKind"] {
                    guard let raw = projected.stringValue, let known = WidgetSampleKind(rawValue: raw) else {
                        return status(.error)
                    }
                    kind = known
                } else {
                    kind = WidgetSampleKind.derive(page: page)
                }
                rows = kind.example(chinese: chinese)
            }
            let limit = declaration?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
            return Self(title: title, size: size, rows: rows, trend: trendPoints(rows.prefix(limit)),
                        message: message, presentation: declaration)
        } catch {
            // Never substitute a plausible legacy reading for malformed samples.
            return status(.error)
        }
    }

    /// A chart is optional and data-driven. Only a series of strictly increasing
    /// clock labels with a common unit can be plotted. Do not draw connections
    /// between the unrelated measurements of a typical summary widget.
    static func trendPoints(_ rows: ArraySlice<WidgetFaceRow>) -> [Double] {
        guard rows.count >= 2, let first = rows.first else { return [] }
        var previous = ""
        var unit: String?
        var points = [Double]()
        for row in rows {
            guard row.detail == first.detail,
                  row.title.wholeMatch(of: /(?:[01][0-9]|2[0-3]):[0-5][0-9]/) != nil, row.title > previous,
                  let match = row.value.wholeMatch(of: /([+-]?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?)([ %A-Za-z\p{Han}]*)/),
                  let value = Double(match.1.replacingOccurrences(of: ",", with: "")), value.isFinite
            else { return [] }
            let currentUnit = String(match.2)
            if let unit, currentUnit != unit { return [] }
            previous = row.title
            unit = currentUnit
            points.append(value)
        }
        return points
    }
}

private extension WidgetSampleKind {
    /// Static examples for installed releases that predate the presentation
    /// contract. Deliberately independent of the calendar, clock and locale data.
    func example(chinese: Bool) -> [WidgetFaceRow] {
        func text(_ english: String, _ simplified: String) -> String { chinese ? simplified : english }
        func row(_ english: String, _ simplified: String, _ value: String, _ detail: String? = nil) -> WidgetFaceRow {
            WidgetFaceRow(title: text(english, simplified), value: value, detail: detail)
        }
        switch self {
        case .events:
            return [row("Design review", "设计评审", "10:30", text("Studio B", "会议室 B")),
                    row("Lunch", "午餐", "12:00"), row("Project sync", "项目进度会", "14:30"),
                    row("Workshop", "工作坊", "16:00")]
        case .tasks:
            return [row("Review draft", "审阅初稿", "09:30"), row("Prepare slides", "准备幻灯片", "14:00"),
                    row("Send notes", "发送纪要", "16:30")]
        case .review:
            return [row("Cards due", "待复习", "12"), row("Vocabulary", "词汇", "8"), row("History", "历史", "4")]
        case .reading:
            return [row("The night sky", "夜空", "68%"), row("Cities in bloom", "花园城市", "32%")]
        case .journey:
            return [row("Airport express", "机场快线", "08:40"), row("Boarding", "登机", "10:15")]
        case .file:
            return [row("Outline.pdf", "提纲.pdf", "1.2 MB"), row("Interview.txt", "访谈.txt", "24 KB")]
        case .art:
            return [row("Garden at dusk", "黄昏花园", "1895"), row("Folding screen", "折屏", "1720")]
        case .entries:
            return [row("Field notes", "考察笔记", "10:30"), row("Blue hour", "蓝调时刻", "09:00"),
                    row("May workshop", "五月工作坊", "08:10")]
        case .unread: return [row("Unread", "未读邮件", "12", "10:30")]
        case .important: return [row("Important mail", "重要邮件", "3", "10:30")]
        case .pending: return [row("Awaiting reply", "待回复", "4", "10:30")]
        case .received: return [row("Received today", "今日收到", "18", "10:30")]
        case .posts:
            return [row("Drafts", "草稿", "3"), row("Scheduled", "已排期", "2")]
        case .health:
            return [row("Steps", "步数", "6,420"), row("Active time", "活动时长", text("36 min", "36 分钟"))]
        case .net:
            return [row("Net balance", "净额", "+1,250.40 USD"), row("Income", "收入", "+1,800.00 USD"),
                    row("Expenses", "支出", "−549.60 USD")]
        case .invoices:
            return [row("Invoices due", "到期账单", "3"), row("Outstanding", "未结清", "675.00 USD")]
        case .requests, .hitRate:
            let values = self == .requests ? ["1,200", "1,450", "1,380", "1,800"] : ["84%", "91%", "87%", "95%"]
            return zip(["00:00", "04:00", "08:00", "12:00"], values).map {
                WidgetFaceRow(title: $0.0, value: $0.1)
            }
        case .weather:
            return [row("Partly cloudy", "多云", "21 °C"), row("Chance of rain", "降雨概率", "15%")]
        case .nutrition:
            return [row("Energy", "能量", "1,240 kcal"), row("Protein", "蛋白质", "58 g"), row("Fat", "脂肪", "36 g")]
        case .elapsed:
            return [row("Research", "调研", "00:42:15"), row("Writing", "写作", "01:20:00")]
        case .system:
            return [row("CPU", "处理器", "18%"), row("Memory pressure", "内存压力", text("Low", "低"))]
        case .room:
            return [row("Study", "书房", "22 °C"), row("Living room", "客厅", "24 °C")]
        case .repository:
            return [row("Changed files", "已修改文件", "5"), row("Branch", "分支", "main")]
        case .status:
            return [row("Service", "服务", text("Active", "运行中")), row("Checked", "已检查", "10:30")]
        case .issueCount:
            return [row("Errors", "错误", "3"), row("Last check", "上次检查", "10:30")]
        case .total:
            return [row("Total", "合计", "24"), row("Updated", "更新时间", "10:30")]
        }
    }
}

/// Keep menu and panel descriptions tied to the same export. The chat
/// renderer resets zoom for PNG. A component PNG retains the chosen axes.
enum PlotExportChoice {
    case chat(filtered: Bool, rows: Int)
    case component

    func title(chinese: Bool) -> String {
        switch self {
        case let .chat(filtered, rows):
            let series = filtered ? (chinese ? "可见系列" : "Visible series") : (chinese ? "全部数据" : "All data")
            let count = chinese ? "\(rows) 行" : "\(rows) " + (rows == 1 ? "row" : "rows")
            return series + " (" + count + ")"
        case .component: return chinese ? "图表" : "Chart"
        }
    }

    func label(png: Bool, chinese: Bool) -> String {
        switch self {
        case .chat:
            if png { return chinese ? "完整范围图片（PNG）" : "Full-range image (PNG)" }
            return chinese ? "原始数据行（CSV）" : "Source rows (CSV)"
        case .component:
            if png { return chinese ? "当前范围图片（PNG）" : "Current range (PNG)" }
            return chinese ? "所有系列和交点（CSV）" : "All series and intersections (CSV)"
        }
    }

    func file(png: Bool, chinese: Bool) -> ReadingExport {
        let basename: String
        switch self {
        case .chat(let filtered, _): basename = filtered ? "Chart-filtered" : "Chart"
        case .component: basename = png ? "Chart" : "Data"
        }
        let format = label(png: png, chinese: chinese)
        let scope = switch self {
        case .chat: title(chinese: chinese) + "\n" + format
        case .component: format
        }
        return ReadingExport(basename: basename, suffix: png ? "png" : "csv", scope: scope)
    }
}

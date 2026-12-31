/// Keep menu and panel descriptions tied to the same export. The chat
/// renderer resets zoom for PNG. A component PNG retains the chosen axes.
enum PlotExportChoice {
    case chat(filtered: Bool, rows: Int)
    case component

    func title(language: AppLanguage) -> String {
        switch self {
        case let .chat(filtered, rows):
            return filtered
                ? L10n.plural("plot.visibleSeries", count: rows, language: language)
                : L10n.plural("plot.allData", count: rows, language: language)
        case .component: return L10n.text("Chart", id: "plot.chart", language: language)
        }
    }

    func label(png: Bool, language: AppLanguage) -> String {
        switch self {
        case .chat:
            if png { return L10n.text("Full-range image (PNG)", language: language) }
            return L10n.text("Source rows (CSV)", language: language)
        case .component:
            if png { return L10n.text("Current range (PNG)", language: language) }
            return L10n.text("All series and intersections (CSV)", language: language)
        }
    }

    func file(png: Bool, language: AppLanguage) -> ReadingExport {
        let basename: String
        switch self {
        case .chat(let filtered, _): basename = filtered ? "Chart-filtered" : "Chart"
        case .component: basename = png ? "Chart" : "Data"
        }
        let format = label(png: png, language: language)
        let scope = switch self {
        case .chat: title(language: language) + "\n" + format
        case .component: format
        }
        return ReadingExport(basename: basename, suffix: png ? "png" : "csv", scope: scope)
    }
}

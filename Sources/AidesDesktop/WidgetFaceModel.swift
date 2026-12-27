import AidesCore
import Foundation

enum WidgetFaceState: String, Sendable, CaseIterable {
    case normal, empty, error, denied, loading, offline, expired, setup

    func caption(chinese: Bool) -> String? {
        switch self {
        case .normal: nil
        case .empty: chinese ? "暂无结果" : "No results"
        case .error: chinese ? "无法载入数据" : "Could not load data"
        case .denied: chinese ? "访问被拒绝" : "Access denied"
        case .loading: chinese ? "正在载入…" : "Loading…"
        case .offline: chinese ? "离线" : "Offline"
        case .expired: chinese ? "访问权限已过期" : "Access expired"
        case .setup: chinese ? "需要设置" : "Setup required"
        }
    }
}

/// Final display strings only. Provider data must have gone through the
/// appropriate access check and the page's field formatters before this point.
struct WidgetFaceRow: Equatable, Sendable {
    let title: String
    let value: String
    let detail: String?

    init(title: String, value: String, detail: String? = nil) {
        self.title = title
        self.value = value
        self.detail = detail
    }
}

/// No session, binding, defaults store, cache, timer or operation closure. In
/// particular the live initializer never falls back to the package sample.
struct WidgetFaceModel: Equatable, Sendable {
    let title: String
    let size: WidgetGridSize
    let state: WidgetFaceState
    let rows: [WidgetFaceRow]
    let trend: [Double]
    let message: String?

    init(title: String, size: WidgetGridSize, state: WidgetFaceState = .normal,
         rows: [WidgetFaceRow] = [], trend: [Double] = [], message: String? = nil,
         presentation: WidgetPresentation? = nil) {
        self.title = title
        self.size = size
        self.state = state == .normal && rows.isEmpty ? .empty : state
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        self.rows = self.state == .normal ? Array(rows.prefix(limit)) : []
        // Never join over missing measurements, or plot an unbounded history.
        self.trend = self.state == .normal && (2...48).contains(trend.count) && trend.allSatisfy(\.isFinite)
            ? trend : []
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.message = message
        } else {
            self.message = self.state.caption(chinese: DesktopLocalization.shared.language.resolved == .simplifiedChinese)
        }
    }

    var accessibilityLabel: String {
        var parts = [title]
        if let message { parts.append(message) }
        for row in rows {
            parts.append(row.title)
            parts.append(row.value)
            if let detail = row.detail { parts.append(detail) }
        }
        // A derived series is already spoken together with its times and units.
        if !trend.isEmpty, trend != Self.trendPoints(rows[...]) {
            parts.append(trend.map { $0.formatted() }.joined(separator: ", "))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

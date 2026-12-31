import AidesCore
import Foundation

enum WidgetFaceState: String, Sendable, CaseIterable {
    case normal, empty, error, denied, loading, offline, expired, setup

    func caption(language: AppLanguage) -> String? {
        switch self {
        case .normal: nil
        case .empty: L10n.text("No results", id: "widget.status.empty", language: language)
        case .error: L10n.text("Could not load data", id: "widget.status.error", language: language)
        case .denied: L10n.text("Access denied", id: "widget.status.denied", language: language)
        case .loading: L10n.text("Loading…", id: "widget.status.loading", language: language)
        case .offline: L10n.text("Offline", id: "widget.status.offline", language: language)
        case .expired: L10n.text("Access expired", id: "widget.status.expired", language: language)
        case .setup: L10n.text("Setup required", id: "widget.status.setup", language: language)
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
    let statusCaption: String?

    init(title: String, size: WidgetGridSize, state: WidgetFaceState = .normal,
         rows: [WidgetFaceRow] = [], trend: [Double] = [], message: String? = nil,
         presentation: WidgetPresentation? = nil, language: AppLanguage = DesktopLocalization.shared.language) {
        self.title = title
        self.size = size
        self.state = state == .normal && rows.isEmpty ? .empty : state
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        self.rows = self.state == .normal ? Array(rows.prefix(limit)) : []
        // Never join over missing measurements, or plot an unbounded history.
        self.trend = self.state == .normal && (2...48).contains(trend.count) && trend.allSatisfy(\.isFinite)
            ? trend : []
        self.statusCaption = self.state == .normal ? nil :
            self.state.caption(language: language)
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.message = message
        } else {
            self.message = statusCaption
        }
    }

    /// Only a complete opening sentence may replace a long explanation.
    /// The unabridged copy is retained for assistive technology and tooltips.
    var firstStatusSentence: String? {
        guard state != .normal, let message, message != statusCaption else { return nil }
        var first: String?
        message.enumerateSubstrings(in: message.startIndex..., options: .bySentences) { sentence, _, _, stop in
            first = sentence?.trimmingCharacters(in: .whitespacesAndNewlines)
            stop = true
        }
        guard let first, !first.isEmpty, first != message, first != statusCaption else { return nil }
        return first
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
            parts.append(trend.map { $0.formatted(.number.locale(L10n.locale)) }.joined(separator: ", "))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

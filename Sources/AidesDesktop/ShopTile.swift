import AidesCore
import SwiftUI

/// Only a currently granted, explicitly fetched first page can supply rows.
/// Keep the page boundary visible even when the title is a user-defined alias.
@MainActor
struct ShopWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let language: AppLanguage

    private func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        .init(title:title, size:size, state:state,
              message:message, presentation:presentation, language: language)
    }

    func model(online: Bool, foreground: Bool, configured: Bool, grant: ShopTileAccess?,
               session: ServiceWidgetSession, checking: Bool) -> WidgetFaceModel {
        guard online else { return status(.offline, ExternalServiceState.offline.message) }
        guard foreground else { return status(.loading) }
        guard configured else {
            return status(.setup, L10n.lookup("shop.setup", language: language))
        }
        guard let grant else {
            return status(.denied, L10n.lookup("shop.access", language: language))
        }
        guard !checking, !session.busy else { return status(.loading) }
        if let failure = session.failure {
            return status(session.deadline == nil ? .expired : .error, failure)
        }
        let filter = grant.filter
        guard let snapshot = session.snapshot else {
            let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
            let scope = L10n.text("Page 1, available < \(threshold)", id: "shop.firstPageFilter", language: language)
            return status(.empty, "\(scope)\n\(filter.shop)\n#\(filter.location)")
        }
        guard session.current(grant.lease) else { return status(.expired) }
        guard snapshot.failures.isEmpty, let data = snapshot.data["low"] else {
            return status(.error, snapshot.failures.first ?? ExternalServiceState.unavailable.message)
        }
        return result(data, filter:filter)
    }

    func result(_ data: ComponentJSON, filter: ShopTileFilter) -> WidgetFaceModel {
        guard let stock = ShopTileStock(data,filter:filter) else {
            if let issue = ExternalServiceState.notice(data), [.offline,.rateLimited].contains(issue) {
                return status(issue == .offline ? .offline : .error, issue.message)
            }
            return status(.error, ExternalServiceState.unavailable.message)
        }
        let partial = stock.hasMore || stock.unknown > 0 || stock.untracked > 0
        let warning = L10n.lookup("shop.partial", language: language)
        guard !stock.variants.isEmpty else {
            let empty = L10n.lookup("shop.noMeasuredMatchesFirstPage", language: language)
            return status(.empty, partial ? warning + "\n" + empty : empty)
        }
        let threshold = filter.threshold.formatted(.number.locale(L10n.locale))
        let scope = L10n.text("Page 1, available < \(threshold)", id: "shop.firstPageFiltered", language: language)
        let count = stock.variants.count
        let total = L10n.plural("shop.lowCount", count: count, language: language)
        let time = stock.asOf.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute())
        let detail = L10n.text("\(stock.warehouse), \(time)", id: "shop.asOf", language: language)
        var rows = [WidgetFaceRow(title: scope, value: total, detail: detail)]
        let limit = presentation?.maxRows(for:size) ?? WidgetPresentation.rowLimit(for:size)
        for row in stock.variants.prefix(limit - 1) {
            rows.append(WidgetFaceRow(title:row.title,value:L10n.plural("shop.units", count: row.available, language: language),
                                      detail:"#\(row.id)"))
        }
        return .init(title: title, size: size, rows: rows, message: partial ? warning : nil,
                     presentation: presentation, language: language)
    }
}

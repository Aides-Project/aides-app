import AidesCore
import SwiftUI

struct SentryTileSummary: View {
    let trend: SentryTileTrend
    let language: AppLanguage

    private func stamp(_ date: Date) -> String {
        let locale = L10n.locale
        return date.formatted(Date.FormatStyle(date:.numeric,time:.standard,locale:locale,timeZone:.gmt))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            switch trend.outcome {
            case let .counts(current,previous,delta):
                let locale = L10n.locale
                let currentCount = current.formatted(.number.locale(locale))
                let previousCount = previous.formatted(.number.locale(locale))
                Text(verbatim: currentCount).desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
                    .accessibilityLabel(Text(verbatim: L10n.text("Current \(currentCount)", id: "sentry.trend.current", language: language)))
                let change = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
                NativeReportLine {
                    Text(verbatim: L10n.text("Previous \(previousCount)", id: "sentry.trend.previous", language: language))
                    Text(verbatim: L10n.text("Change \(change)", id: "sentry.trend.change", language: language))
                }.desktopUIFont(.callout).monospacedDigit()
            case .partial:
                Text(verbatim: L10n.text("Incomplete scan. Counts unknown. Try a shorter period in the view.", language: language))
            case .empty:
                Text(verbatim: L10n.text("No comparison. Check the project and environment.", language: language))
            case .rateLimited(let seconds):
                Text(verbatim: L10n.plural("sentry.summary.retry", count: seconds, language: language))
            case .offline:
                Text(verbatim: L10n.text("Sentry offline. Reconnect and retry.", language: language))
            case .forbidden:
                Text(verbatim: L10n.text("Review event read access in Accounts.", language: language))
            case .unavailable:
                Text(verbatim: L10n.text("Trend unavailable. Retry later.", language: language))
            }
            Text(verbatim: L10n.text("\(stamp(trend.start)) – \(stamp(trend.end)) UTC", language: language)).desktopUIFont(.caption)
            Text(verbatim: L10n.text("Updated \(stamp(trend.fetched)) UTC", language: language))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityElement(children:.combine)
    }
}

@MainActor enum SentryTile {
    static func widgetFace(title: String, size: WidgetGridSize, presentation: WidgetPresentation?, language: AppLanguage,
                           online: Bool, active: Bool, grant: SentryTileFocus?,
                           result: SentryTileSession.State?) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state,
                            message: message, presentation: presentation, language: language)
        }
        guard online else { return status(.offline, L10n.text("Reconnect the workspace.", language: language)) }
        guard active else { return status(.loading) }
        guard let grant else {
            return status(.denied, L10n.text("Allow trend reads for this project and environment in Area Settings.", language: language))
        }
        // Only the authorized Sentry scope, never an optional linked repository or deployment.
        let scope = grant.access.resource.components(separatedBy: "/")
        let context = L10n.text("Project \(scope[1]) / \(scope[2])", language: language)
        switch result {
        case nil:
            return status(.empty, L10n.text("Check weekly trend", language: language) + "\n" + context)
        case .loading: return status(.loading)
        case .failure(let message): return status(.error, message)
        case .received(let trend):
            switch trend.outcome {
            case let .counts(current, previous, delta):
                let locale = L10n.locale
                let change = delta.formatted(.number.sign(strategy: .always(includingZero: false)).locale(locale))
                let rows = [
                    WidgetFaceRow(title: L10n.text("Unresolved (7d)", language: language),
                                  value: current.formatted(.number.locale(locale)), detail: context),
                    WidgetFaceRow(title: L10n.text("Prior 7 days", language: language),
                                  value: previous.formatted(.number.locale(locale))),
                    WidgetFaceRow(title: L10n.text("Change", id: "sentry.trend.delta", language: language), value: change),
                    WidgetFaceRow(title: L10n.text("Updated", id: "sentry.tile.updated", language: language),
                                  value: String(trend.fetched.ISO8601Format().prefix(16)).replacingOccurrences(of: "T", with: " ") + " UTC")
                ]
                return WidgetFaceModel(title: title, size: size, rows: rows, presentation: presentation, language: language)
            case .empty: return status(.empty, L10n.text("No comparison available.", language: language))
            case .partial: return status(.error, L10n.text("Incomplete scan. Counts unknown.", language: language))
            case .offline: return status(.offline, L10n.text("Sentry offline.", language: language))
            case .forbidden: return status(.denied, L10n.text("Review event read access.", language: language))
            case .rateLimited(let seconds):
                return status(.error, L10n.plural("sentry.tile.retry", count: seconds, language: language))
            case .unavailable: return status(.error, L10n.text("Trend unavailable.", language: language))
            }
        }
    }
}

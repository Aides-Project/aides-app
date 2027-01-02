import AidesCore
import SwiftUI

/// Rebuild the projection from the current lease on every draw. In particular,
/// an incomplete week may still open its filter, but must never claim zero.
enum XeroTileFace {
    case status(WidgetFaceState, String?)
    case ready(XeroTileAccess, XeroTileWeek?)

    @MainActor
    init(online: Bool, foreground: Bool, grant: XeroTileAccess?, session: ServiceWidgetSession) {
        guard online else { self = .status(.offline, ExternalServiceState.offline.message); return }
        guard foreground else { self = .status(.loading, nil); return }
        guard let grant else { self = .status(.denied, nil); return }
        if session.busy { self = .status(.loading, nil) }
        else if let week = grant.week(in: session) { self = .ready(grant, week) }
        else if let failure = session.failure {
            self = .status(session.deadline == nil ? .expired : .error, failure)
        } else if let snapshot = session.snapshot, session.current(grant.lease) {
            let issue = snapshot.data["week"].flatMap(ExternalServiceState.notice) ?? .unavailable
            self = .status(.error, issue.message)
        } else {
            self = .ready(grant, nil)
        }
    }

    var week: XeroTileWeek? {
        if case .ready(_, let week) = self { week } else { nil }
    }

    @MainActor
    func model(title: String, size: WidgetGridSize, presentation: WidgetPresentation?,
               language: AppLanguage, missingView: Bool) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String?) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state,
                            message: message, presentation: presentation, language: language)
        }
        switch self {
        case .status(.denied, _):
            return status(.denied, L10n.text("Choose a Xero organisation and allow bill checks in Area Settings.", language: language))
        case let .status(state, message): return status(state, message)
        case let .ready(grant, week):
            let suffix = String(grant.tenant.suffix(8))
            let organisation = L10n.text("Org …\(suffix)", language: language)
            guard let week else {
                let check = L10n.text("Check this week’s bills", language: language)
                return status(.empty, "\(check)\n\(organisation)\n\(grant.accountLabel)")
            }
            let warning = missingView ? L10n.text("Choose a compatible view in Area Settings.", language: language) : nil
            guard let count = week.count else {
                let partial = L10n.text("Incomplete results. Count unknown.", language: language)
                return status(.error, [partial, warning].compactMap { $0 }.joined(separator: "\n"))
            }
            let locale = L10n.locale
            let dates = L10n.text("\(week.from) – \(week.to)", language: language)
            let stamp = week.fetched.ISO8601Format().replacingOccurrences(of: "T", with: " ")
                .replacingOccurrences(of: "Z", with: " UTC")
            // The compact two-column list omits detail labels. Identify the
            // organisation in its first row even when the card has an alias.
            let compactList = size == .medium && (presentation?.maxRows(for: size) ?? 3) > 1
            let label = L10n.text("Unpaid bills due", language: language)
            let rows = [
                WidgetFaceRow(title: compactList ? label + "\n" + organisation : label,
                              value: count.formatted(.number.locale(locale)), detail: compactList ? nil : organisation),
                WidgetFaceRow(title: L10n.text("Due (UTC)", language: language), value: dates),
                WidgetFaceRow(title: L10n.text("Updated", id: "xero.tile.updated", language: language), value: stamp),
                WidgetFaceRow(title: L10n.text("Account", id: "xero.account", language: language), value: grant.accountLabel)
            ]
            return WidgetFaceModel(title: title, size: size, rows: rows, message: warning, presentation: presentation, language: language)
        }
    }
}

struct XeroTileSummary: View {
    let week: XeroTileWeek
    let language: AppLanguage

    var body: some View {
        let locale = L10n.locale
        VStack(alignment:.leading,spacing:4) {
            Text(verbatim: L10n.text("Outstanding bills due", language: language)).desktopUIFont(.callout)
            Text(verbatim: L10n.text("\(week.from) – \(week.to) UTC", language: language)).desktopUIFont(.caption)
            if let count = week.count {
                Text(verbatim:count.formatted(.number.locale(locale)))
                    .desktopUIFont(.largeTitle,weight:.semibold).monospacedDigit()
            } else {
                Text(verbatim: L10n.text("Incomplete results. Count unknown.", language: language))
                    .foregroundStyle(DesktopWarning())
            }
            let stamp = week.fetched.formatted(.dateTime.year().month().day().hour().minute().second()
                .timeZone().locale(locale))
            Text(verbatim: L10n.text("Updated \(stamp)", language: language)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        .fixedSize(horizontal:false,vertical:true)
        .accessibilityElement(children:.combine)
    }
}

import AidesCore
import SwiftUI

/// Opening or scrolling to this card never requests data from Sentry.
struct SentryTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
    @ViewState private var showingDetails = false
    @ViewState private var visible = false
    @ViewState private var session = SentryTileSession()
    @ViewState private var work: Task<Void,Never>?

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var focus: SentryTileFocus? {
        if let id = workspace.currentWorkspaceID, client.catalog?["workspaceID"] != .string(id.uuidString) { return nil }
        return SentryTileFocus(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                               online:online,active:active && phase == .active,visible:visible)
    }

    private func clear() {
        showingDetails = false
        work?.cancel()
        work = nil
        session.clear()
    }

    private func read(_ expected: SentryTileFocus) {
        guard focus == expected, work == nil else { return }
        work = Task {
            guard !Task.isCancelled, focus == expected else { return }
            await session.read(client,widget:binding,current:{ focus == expected ? expected : nil })
            if !Task.isCancelled { work = nil }
        }
    }

    var body: some View {
        let grant = focus
        let deadline = session.deadline
        let package = client.installations.first(where:{ $0["id"] == binding["installation"] })
        let copy = ComponentCopy(tables:package?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
        let language = copy.controlLanguage
        let check = copy.message("tile.check") ?? L10n.text("Check weekly trend", language: language)
        let alias = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let name = widgetTitle ?? (alias.isEmpty ? copy.message("widget.sentry.name") ?? title : alias)
        let result = session.result(for: grant)
        let model = Self.widgetFace(title: name, size: size, presentation: presentation, language: language,
                                    online: online, active: visible && active && phase == .active,
                                    grant: grant, result: result)
        WidgetFace(model: model, open: openView(grant)) {
            if let grant {
                let info = L10n.text("Source details", language: language)
                Button { showingDetails = focus == grant } label: {
                    Label(info, systemImage: "info.circle")
                        .frame(minWidth: 20, minHeight: 20).contentShape(.rect)
                }
                .help(info)
                .accessibilityIdentifier("sentry-trend-details")
                .desktopPopover(isPresented: $showingDetails) {
                    if focus == grant { details(grant, language: language) }
                }
                Button { read(grant) } label: {
                    Text(verbatim: L10n.text("Check", id: "sentry.tile.check", language: language))
                        .desktopUIFont(.callout, weight: .medium)
                        .frame(minHeight: 20).contentShape(.rect)
                }
                .disabled(result == .loading || result?.limited == true)
                .help(check)
                .accessibilityLabel(Text(verbatim: check))
                .accessibilityIdentifier("sentry-trend-read")
            }
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            if !shown { clear() }
            visible = shown
        }
        .onDisappear { clear() }
        .onChange(of:grant) { clear() }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled, session.deadline == deadline { clear() }
        }
    }

    private func openView(_ grant: SentryTileFocus?) -> (() -> Void)? {
        guard let grant, grant.canOpen(client, widget: binding) else { return nil }
        return {
            guard focus == grant, grant.canOpen(client, widget: binding) else { return }
            clear()
            _ = navigate("sentry")
        }
    }

    private func details(_ grant: SentryTileFocus, language: AppLanguage) -> some View {
        let scope = grant.access.resource.components(separatedBy: "/")
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: grant.access.label).desktopUIFont(.headline)
            Text(verbatim: L10n.text("Organization \(scope[0])", language: language))
            Text(verbatim: L10n.text("Project \(scope[1])", language: language))
            Text(verbatim: L10n.text("Environment \(scope[2])", language: language))
            Text(verbatim: L10n.text("Last 7 days vs. prior 7 in UTC. Each counts distinct issues seen then that remain unresolved now.", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if !grant.canOpen(client, widget: binding) {
                Text(verbatim: L10n.text("In Area Settings, use the same connection, project and environment for the Sentry view.", language: language))
            }
            if case .received(let trend) = session.result(for: grant) {
                SentryTileSummary(trend: trend, language: language)
            }
        }
    }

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

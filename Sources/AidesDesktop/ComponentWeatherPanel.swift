import AidesCore
import AppKit
import SwiftUI

/// Both the View and Widget bypass result controls, copy actions and component
/// expressions. The host owns the attribution, warnings and visibility lease.
struct ComponentWeatherPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let navigate: (String) -> Bool
    var requestedDay: String? = nil

    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @ViewState private var failureState = WidgetFaceState.error
    @ViewState private var inWindow = false
    @ViewState private var inViewport = false
    private var visible: Bool { inWindow && inViewport }
    @ViewState private var restart = UUID()
    @ViewState private var loaded: WeatherSession?
    @ViewState private var page: ComponentPage?
    @ViewState private var report: WeatherDisplay?
    @ViewState private var failure: String?

    private var widget: Bool { binding.text("kind") == "widget" }
    private var eligible: Bool { ApplePrivacy.permits(profile: WeatherSession.profile) }
    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }
    private var session: WeatherSession? {
        guard eligible, online, visible,
              let active = WeatherSession(client:client, binding:binding, restart:restart),
              workspace.state.devices.contains(where: { $0.id == active.target }) else { return nil }
        return active
    }

    private var destination: String? {
        guard widget, let entry = page?.content["target"]?.stringValue,
              client.pageDestination(entry, from: binding) != nil else { return nil }
        return entry
    }

    private var heading: some View {
        Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
    }

    var body: some View {
        let active = session
        Group {
            if widget {
                tile(active)
                    .privacySensitive()
                    .accessibilityIdentifier(eligible ? "weather-widget" : "weather-unavailable")
            } else {
                forecastView(active)
            }
        }
        .background { MonitorWindowVisibility { inWindow = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { inViewport = $0 }
        .task(id: active) {
            clear()
            guard let active else { return }
            do {
                if widget {
                    page = try await active.loadPage(client: client, current: { session == active })
                    loaded = active
                    return
                }
                let result = try await active.read(client: client, current: { session == active })
                loaded = active
                (page, report) = result
                // No timer-driven queries. Expiry purges data and requires a new read.
                let delay = max(0, result.1.expiry.timeIntervalSinceNow)
                try await Task.sleep(for: .seconds(delay))
                if session == active { report = nil }
            } catch {
                guard !Task.isCancelled, session == active else { return }
                report = nil
                loaded = active
                failureState = WeatherWidgetFace.failureState(error)
                failure = L10n.error(error.localizedDescription)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            if report?.current(at: .now) != true { report = nil }
        }
        .onDisappear { clear() }
    }

    private func forecastView(_ active: WeatherSession?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                heading
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
                Button { restart = UUID() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly).help(L10n.text("Reload")).disabled(active == nil || loaded != active)
            }.buttonStyle(.plain)
            if !eligible {
                Text(L10n.text("Apple Weather is unavailable in this build of Aides."))
                    .accessibilityIdentifier("weather-unavailable")
                Text(verbatim: WeatherSetup.separateSource)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            } else if !online {
                Text(L10n.text("Offline"))
            } else if let active {
                if let source = AppleBindingSummary.label(active.connector, page: binding,
                                                         deviceName: { workspace.deviceLabel($0) }) {
                    Text(verbatim: source)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                if loaded != active {
                    ProgressView().controlSize(.small)
                } else if let failure {
                    Text(verbatim: failure).foregroundStyle(DesktopWarning())
                } else if let page, let report, report.current(at: .now) {
                    if let requestedDay {
                        ForecastCoverage(day:requestedDay,dates:report.values.items("daily").map { $0.text("day") })
                    }
                    WeatherForecastContent(report: report, onCredit: { url, image in
                        guard session == active, active == loaded else { return }
                        client.widgetValues.publish(.init(view: binding, report: report, markURL: url, mark: image),
                                                    from: active, client: client)
                    }) { image, failed in
                        if let image {
                            WeatherReadings(report: report, copy: page.copy, widget: false, image: image)
                        } else if failed {
                            Text(verbatim: WeatherDisplay.Failure.attribution.localizedDescription).foregroundStyle(DesktopWarning())
                        } else {
                            ProgressView().controlSize(.small).accessibilityLabel(Text(verbatim: report.name))
                        }
                    }.id(active.restart)
                } else {
                    Text(verbatim: WeatherDisplay.Failure.expired.localizedDescription)
                }
            } else if visible {
                Text(L10n.text("Device unavailable. Check access and reconnect."))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineLimit(nil)
    }

    @ViewBuilder private func tile(_ active: WeatherSession?) -> some View {
        let face = WeatherWidgetFace(title: dashboardTitle ?? alias, size: size, presentation: presentation)
        if let active, active == loaded, let page {
            if let snapshot = client.widgetValues.forecast(active, client: client),
               snapshot.markURL == (scheme == .dark ? snapshot.report.dark : snapshot.report.light) {
                TimelineView(.explicit([Date.now, snapshot.report.expiry])) { context in
                    if snapshot.report.current(at: context.date) {
                        let model = face.project(snapshot.report, copy: page.copy, mark: snapshot.mark, failed: false)
                        WidgetFace(model: model, open: navigation(active)) {
                            if model.state == .normal {
                                WeatherCreditButton(report: snapshot.report, copy: page.copy, image: snapshot.mark)
                            }
                        }
                        .environment(\.layoutDirection, page.copy.direction)
                    } else {
                        WidgetFace(model: face.status(.empty, L10n.text("No recent check")), open: navigation(active))
                    }
                }
            } else {
                WidgetFace(model: face.status(.empty, L10n.text("No recent check")), open: navigation(active))
            }
        } else {
            let model = face.status(eligible: eligible, online: online, visible: visible,
                                    authorized: active != nil, loaded: active == loaded,
                                    failure: failure, failureState: failureState)
            WidgetFace(model: model, open: navigation(active))
                .help(model.message ?? "")
        }
    }

    private func navigation(_ active: WeatherSession?) -> (() -> Void)? {
        guard let active, active == loaded, let entry = destination else { return nil }
        return {
            guard session == active, loaded == active, destination == entry else { return }
            _ = navigate(entry)
        }
    }

    private func clear() {
        loaded = nil
        page = nil
        report = nil
        failure = nil
    }
}

private struct WeatherForecastContent<Content: View>: View {
    let report: WeatherDisplay
    let onCredit: (URL, CGImage) -> Void
    @ViewBuilder var content: (CGImage?, Bool) -> Content
    @Environment(\.colorScheme) private var scheme
    @ViewState private var mark: (url: URL, image: CGImage)?
    @ViewState private var failed: URL?

    private var markURL: URL { scheme == .dark ? report.dark : report.light }

    var body: some View {
        let url = markURL
        let image = mark?.url == url && report.current(at: .now) ? mark?.image : nil
        content(image, failed == url)
            .task(id: url) {
                failed = nil
                mark = nil
                guard report.current(at: .now) else { return }
                do {
                    let image = try await WeatherAttributionAccess.load(url)
                    guard !Task.isCancelled, report.current(at: .now), markURL == url else { return }
                    mark = (url, image)
                    onCredit(url, image)
                } catch {
                    if !Task.isCancelled { failed = url }
                }
            }
    }
}

/// The mark opens the same verified legal link, alert issuers, summaries and
/// details as the full view. No additional forecast or artwork request.
struct WeatherCreditButton: View {
    let report: WeatherDisplay
    let copy: ComponentCopy
    let image: CGImage
    @ViewState private var showing = false

    var body: some View {
        let title = [report.name, copy.message("ui.weather.legal"), copy.message("ui.weather.alertTitle")]
            .compactMap { $0 }.joined(separator: "\n")
        Button { showing = true } label: {
            HStack(spacing: 2) {
                Image(image, scale: 1, label: Text(verbatim: title))
                    .resizable().scaledToFit().frame(width: 70, height: 22)
                Image(systemName: "chevron.down").desktopUIFont(.caption).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .help(title)
        .desktopPopover(isPresented: $showing) {
            if report.current(at: .now) {
                WeatherReadings(report: report, copy: copy, widget: true, image: image)
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

struct WeatherWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?

    static func failureState(_ error: Error) -> WidgetFaceState {
        switch error {
        case WeatherDisplay.Failure.expired: .expired
        case ServerError.response(401, _), ServerError.response(403, _): .denied
        default: .error
        }
    }

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation)
    }

    func status(eligible: Bool, online: Bool, visible: Bool, authorized: Bool, loaded: Bool,
                failure: String?, failureState: WidgetFaceState) -> WidgetFaceModel {
        guard eligible else {
            return status(.setup, L10n.text("Apple Weather is unavailable in this build of Aides.") +
                          "\n" + WeatherSetup.separateSource)
        }
        guard online else { return status(.offline) }
        guard visible else { return status(.loading) }
        guard authorized else {
            return status(.denied, L10n.text("Device unavailable. Check access and reconnect."))
        }
        guard loaded else { return status(.loading) }
        if let failure { return status(failureState, failure) }
        return status(.expired, WeatherDisplay.Failure.expired.localizedDescription)
    }

    /// No projection without a current, credited read. Only fields already
    /// displayed by the current-conditions widget are eligible.
    func project(_ report: WeatherDisplay, copy: ComponentCopy, mark: CGImage?, failed: Bool,
                 now: Date = .now) -> WidgetFaceModel {
        guard report.current(at: now) else { return status(.expired, WeatherDisplay.Failure.expired.localizedDescription) }
        if failed { return status(.error, WeatherDisplay.Failure.attribution.localizedDescription) }
        guard mark != nil else { return status(.loading) }
        let data = report.values
        guard case let .number(temp) = data["temp"] else { return status(.empty) }
        let value = temp.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...2))) + data.text("unit")
        let condition = data.text("condition")
        let label = AppleRoute.weatherConditionLabel(condition).flatMap { copy.message($0) } ?? condition
        func text(_ key: String) -> String { copy.message("ui.weather." + key) ?? "—" }
        func time(_ key: String) -> String {
            guard let instant = try? Date(data.text(key), strategy: .iso8601) else { return "—" }
            return instant.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: L10n.locale,
                                                       timeZone: report.zone).timeZone(.iso8601(.long)))
        }
        let availability = data.text("alertAvailability")
        var warning: String?
        if !report.alerts.isEmpty {
            warning = text("alertTitle") + " (\(report.alerts.count))"
        } else if availability != "available" {
            warning = text(availability == "unsupported" ? "alertsUnsupported" : "alertsUnavailable")
        }
        let freshness = text(data.text("cacheState"))
        let observation = time("time")
        let compact = (presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)) == 1
        let cached = data.text("cacheState") == "cached"
        var rows = [
            WidgetFaceRow(title: compact && cached ? label + " (" + freshness + ")" : label, value: value,
                          detail: compact ? observation : nil),
            WidgetFaceRow(title: freshness, value: observation, detail: data.text("timeZone"))
        ]
        if size == .large {
            rows.append(WidgetFaceRow(title: text("updated"), value: time("updatedAt")))
        }
        return WidgetFaceModel(title: title, size: size, rows: rows, message: warning, presentation: presentation)
    }
}

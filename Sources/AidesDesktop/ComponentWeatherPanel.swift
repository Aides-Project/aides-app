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

    @ViewState private var inWindow = false
    @ViewState private var inViewport = false
    private var visible: Bool { inWindow && inViewport }
    @ViewState private var restart = UUID()
    @ViewState private var loaded: WeatherSession?
    @ViewState private var page: ComponentPage?
    @ViewState private var report: WeatherDisplay?
    @ViewState private var failure: String?
    @ViewState private var showingSource = false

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
        Text(verbatim: alias).desktopUIFont(widget ? .title3 : .title2, weight: .semibold)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
    }

    var body: some View {
        let active = session
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let destination {
                    Button { _ = navigate(destination) } label: { heading }.help(L10n.text("Open view"))
                } else { heading }
                Button { showingSource.toggle() } label: {
                    Label(L10n.text("Source details"), systemImage: "info.circle")
                }.labelStyle(.iconOnly).help(L10n.text("Source details"))
                    .popover(isPresented: $showingSource) {
                        Text(verbatim: client.pagePresentation(binding).label)
                            .frame(width: 320, alignment: .leading).padding(16)
                    }
                Button { restart = UUID() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload")).disabled(active == nil || loaded != active)
            }.buttonStyle(.plain)
            if !eligible {
                Text(L10n.text("Apple Weather is unavailable in this build of Aides."))
                    .accessibilityIdentifier("weather-unavailable")
                Text(verbatim: WeatherSetup.separateSource)
                    .desktopUIFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !online {
                Text(L10n.text("Offline"))
            } else if let active {
                if let source = AppleBindingSummary.label(active.connector, page: binding,
                                                         deviceName: { workspace.deviceLabel($0) }) {
                    Text(verbatim: [client.entryTitle(active.connector), source].joined(separator:" · "))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                }
                if loaded != active {
                    ProgressView().controlSize(.small)
                } else if let failure {
                    Text(verbatim: failure).foregroundStyle(DesktopWarning())
                } else if let page, let report, report.current(at: .now) {
                    WeatherForecastContent(report: report, copy: page.copy, widget: widget)
                        .id(active.restart)
                } else {
                    Text(verbatim: WeatherDisplay.Failure.expired.localizedDescription)
                }
            } else if visible {
                Text(L10n.text("Device unavailable. Check access and reconnect."))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineLimit(nil)
        .background { MonitorWindowVisibility { inWindow = $0 }.allowsHitTesting(false).accessibilityHidden(true) }
        .onScrollVisibilityChange(threshold: 0.001) { inViewport = $0 }
        .task(id: active) {
            clear()
            guard let active else { return }
            do {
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
                failure = L10n.error(error.localizedDescription)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            if report?.current(at: .now) != true { report = nil }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        loaded = nil
        page = nil
        report = nil
        failure = nil
    }
}

private struct WeatherForecastContent: View {
    let report: WeatherDisplay
    let copy: ComponentCopy
    let widget: Bool
    @Environment(\.colorScheme) private var scheme
    @ViewState private var mark: (url: URL, image: CGImage)?
    @ViewState private var failed: URL?

    private var markURL: URL { scheme == .dark ? report.dark : report.light }

    var body: some View {
        let url = markURL
        Group {
            if let mark, mark.url == url, report.current(at: .now) {
                WeatherReadings(report: report, copy: copy, widget: widget, image: mark.image)
            } else if failed == url {
                Text(verbatim: WeatherDisplay.Failure.attribution.localizedDescription).foregroundStyle(DesktopWarning())
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(Text(verbatim: report.name))
            }
        }
        .task(id: url) {
            failed = nil
            mark = nil
            guard report.current(at: .now) else { return }
            do {
                let image = try await WeatherAttributionAccess.load(url)
                guard !Task.isCancelled, report.current(at: .now), markURL == url else { return }
                mark = (url, image)
            } catch {
                if !Task.isCancelled { failed = url }
            }
        }
    }
}

import AidesCore
import SwiftUI

extension ComponentClient {
    func healthTilePackage(_ widget: ComponentJSON) -> ComponentJSON? {
        guard widget.text("kind") == "widget", GroupSourceConsent.isHealth(widget.text("entry")) else { return nil }
        return installations.first { $0["id"] == widget["installation"] && $0["manifest"]?.fieldID == "health" }
    }

    /// Never pick a different account when the linked page cannot be opened.
    func healthTileChoices(_ widget: ComponentJSON, item: ComponentJSON) -> [HealthReviewChoice] {
        let provider = widget.text("entry")
        guard healthTilePackage(widget) == item, (try? visibleWidget(matching:widget)) != nil,
              let target = pageDestination(provider, from:widget),
              let connector = bindings.first(where: { $0["id"] == widget["connector"] }),
              let account = connections.first(where: { $0["id"] == connector["connection"] }),
              account["serviceOperations"]?.arrayValue != nil,
              item["manifest"]?.items("widgets").first(where: { $0.fieldID == provider })?.strings("requires") ==
                ["connector:" + provider] else { return [] }
        return HealthReviewChoice.candidates(self,item:item).filter { choice in
            guard choice.provider == provider, choice.page.fieldID == target,
                  choice.connector["id"] == widget["connector"],
                  let metric = HealthTileSession.Metric(rawValue:choice.metric) else { return false }
            let resource = provider == "polar" && metric == .activity ? "training" : choice.metric
            return widget["configuration"]?["resource"].map { $0 == .string(resource) } ?? true
        }
    }
}

/// A native surface only. Nothing here is bound to page fields, row actions,
/// the model, a document, a notification, or a refresh timer.
struct HealthTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let item: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @ViewState private var session = HealthTileSession()
    @ViewState private var visible = false
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active

    private var online: Bool { ChatSession(workspace) != nil && !workspace.isPreview }
    private var foreground: Bool { visible && online && active && phase == .active }
    private var provider: String { binding.text("entry") }
    private var choices: [HealthReviewChoice] { client.healthTileChoices(binding,item:item) }
    private var destination: String? { client.pageDestination(provider,from:binding) }

    var body: some View {
        let available = choices
        let face = HealthTileFace(online: online, foreground: foreground, choices: available, session: session)
        let model = face.model(title: dashboardTitle ?? title, size: size, presentation: presentation)
        let navigateToReading: (() -> Void)? = online && destination != nil ? { self.open() } : nil
        WidgetFace(model: model, open: navigateToReading) {
            readingControls(face, available: available)
        }
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { session.clear() }
        }
        .onChange(of:available) { session.clear() }
        .onChange(of:client.widgetRevision) { session.clear() }
        .healthPrivacy(workspace:workspace,client:client,binding:binding,expires:session.deadline) { session.clear() }
    }

    @ViewBuilder
    private func readingControls(_ face: HealthTileFace, available: [HealthReviewChoice]) -> some View {
        ComponentSourceButton(workspace: workspace, client: client, binding: binding)
        switch face {
        case .hidden:
            if let first = available.first {
                DesktopActionMenu(L10n.text("Metric")) {
                    Section {
                        ForEach(available) { option in
                            if let metric = HealthTileSession.Metric(rawValue: option.metric) {
                                Button(metric.name) { show(option, metric: metric) }
                                    .accessibilityIdentifier("health-tile-" + metric.rawValue)
                            }
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: first.label)
                            Text(HealthTileFace.disclosure)
                        }
                    }
                }
                .controlSize(.small)
                .disabled(!foreground)
                .accessibilityLabel(L10n.text("Show one metric"))
                .accessibilityIdentifier("health-tile-select")
            }
        case let .reading(option, metric, result, _):
            if result == .timedOut {
                let retry = L10n.text("Try again")
                Button(retry, systemImage: "arrow.clockwise") { show(option, metric: metric) }
                    .help(retry)
                    .accessibilityIdentifier("health-tile-retry")
            }
            let action = actionTitle(result)
            Button(action, systemImage: hideIcon(result)) { session.clear() }
                .help(action)
                .accessibilityIdentifier("health-tile-hide")
        case .offline, .setup:
            EmptyView()
        }
    }

    private func show(_ option: HealthReviewChoice, metric: HealthTileSession.Metric) {
        let epoch = client.epoch, revision = client.widgetRevision, device = ChatSession(workspace)
        let limits = [binding["expires"]?.intValue, option.page["expires"]?.intValue,
                      option.connector["expires"]?.intValue, client.accountExpiry(for:option.connector)]
        let deadline = limits.compactMap { $0 }.reduce(Date.now.addingTimeInterval(60)) {
            min($0, Date(timeIntervalSince1970:Double($1)))
        }
        session.show(metric, source:option.source, until:deadline, current:{
            foreground && device == ChatSession(workspace) && epoch == client.epoch &&
                revision == client.widgetRevision && choices.contains(option)
        }) {
            try await option.week(client,item:item,widget:binding)
        }
    }

    private func actionTitle(_ result: HealthTileSession.Result) -> String {
        switch result {
        case .loading: L10n.text("Cancel")
        case .average: L10n.text("Hide reading")
        default: L10n.text("Back to metrics")
        }
    }

    private func hideIcon(_ result: HealthTileSession.Result) -> String {
        switch result {
        case .loading: "xmark.circle"
        case .average: "eye.slash"
        default: "chevron.backward"
        }
    }

    private func open() {
        session.clear()
        guard online, destination != nil, (try? client.visibleWidget(matching: binding)) != nil else { return }
        _ = navigate(provider)
    }
}

/// Derive this transient value on each render. A hidden, expired or revoked
/// session never contributes measurements to either the face or its AX label.
enum HealthTileFace {
    case offline, setup, hidden
    case reading(HealthReviewChoice, HealthTileSession.Metric, HealthTileSession.Result, Date)

    @MainActor init(online: Bool, foreground: Bool, choices: [HealthReviewChoice],
                    session: HealthTileSession, now: Date = .now) {
        guard online else { self = .offline; return }
        guard !choices.isEmpty else { self = .setup; return }
        guard foreground, let metric = session.metric,
              let option = choices.first(where: { $0.metric == metric.rawValue }),
              let result = session.result, let deadline = session.deadline, deadline > now
        else { self = .hidden; return }
        self = .reading(option, metric, result, deadline)
    }

    static var disclosure: String {
        L10n.text("Show a 7-day average for up to 1 min.")
    }

    func model(title: String, size: WidgetGridSize, presentation: WidgetPresentation?) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ text: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, message: text, presentation: presentation)
        }
        switch self {
        case .offline: return status(.offline)
        case .setup:
            return status(.setup, L10n.text("Enable a view and metric in Area Settings."))
        case .hidden:
            return status(.setup, Self.disclosure)
        case let .reading(option, metric, result, deadline):
            switch result {
            case .loading: return status(.loading, L10n.text("Reading \(metric.name)…"))
            case .empty: return status(.empty, L10n.text("No measured days in the last 7 days."))
            case .offline: return status(.offline)
            case .denied:
                return status(.denied, L10n.text("Check metric access in Area Settings."))
            case .timedOut: return status(.error, L10n.text("Reading timed out."))
            case .rateLimited:
                return status(.error, L10n.text("Request limit reached. Try later."))
            case .unavailable:
                return status(.error, L10n.text("Unavailable. Check access in the view."))
            case let .average(value, days, partial, fetched):
                let until = deadline.formatted(.dateTime.locale(L10n.locale).hour().minute().second())
                let updated = fetched.formatted(.dateTime.locale(L10n.locale).hour().minute())
                let summary = L10n.text("\(metric.name) avg. \(days)/7")
                let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
                let hide = limit == 1 ? L10n.text("Hides at \(until)") : nil
                let rows: [WidgetFaceRow] = [
                    .init(title: summary, value: formatted(value, metric: metric), detail: hide),
                    .init(title: L10n.text("Hidden at"), value: until),
                    .init(title: L10n.text("Updated", id: "healthTile.updated"), value: updated),
                    .init(title: L10n.text("Source"), value: option.label)
                ]
                return WidgetFaceModel(title: title, size: size, rows: rows,
                                       message: partial ? L10n.text("Partial data") : nil,
                                       presentation: presentation)
            }
        }
    }

    private func formatted(_ value: Double, metric: HealthTileSession.Metric) -> String {
        if metric == .weight {
            return value.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...2))) + L10n.text(" kg")
        }
        return Duration.seconds(value).formatted(.units(allowed:[.hours,.minutes,.seconds],
                                                         width:.abbreviated, maximumUnitCount:2).locale(L10n.locale))
    }
}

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
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active

    private var online: Bool { ChatSession(workspace) != nil && !workspace.isPreview }
    private var foreground: Bool { visible && online && active && phase == .active }
    private var provider: String { binding.text("entry") }
    private var choices: [HealthReviewChoice] { client.healthTileChoices(binding,item:item) }
    private var destination: String? { client.pageDestination(provider,from:binding) }

    var body: some View {
        let available = choices
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                    .frame(maxWidth:.infinity,alignment:.leading)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if !online {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let first = available.first {
                Text(verbatim:first.label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                if foreground, let metric = session.metric,
                   available.contains(where: { $0.metric == metric.rawValue }),
                   let result = session.result, let deadline = session.deadline, deadline > .now {
                    Text(metric.name).desktopUIFont(.headline)
                    reading(result, metric:metric)
                    if case .average = result {
                        let until = deadline.formatted(.dateTime.locale(L10n.locale).hour().minute().second())
                        Text(ccText("Hidden at \(until)", "将于 \(until) 隐藏"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                    NativeReportLine {
                        if result == .timedOut, let option = available.first(where: { $0.metric == metric.rawValue }) {
                            Button(ccText("Try again", "重试")) { show(option,metric:metric) }
                                .accessibilityIdentifier("health-tile-retry")
                        }
                        Button(actionTitle(result)) { session.clear() }
                            .accessibilityIdentifier("health-tile-hide")
                    }
                } else {
                    Label(ccText("Readings hidden", "读数已隐藏"), systemImage:"lock")
                        .foregroundStyle(DesktopSecondary())
                    Text(ccText("Choose a metric to show its 7-day average here for up to a minute.",
                                "选择一项指标，临时显示近 7 天的均值，最多显示 1 分钟。"))
                        .desktopUIFont(.callout)
                    DesktopActionMenu(ccText("Show one metric", "显示单项指标")) {
                        ForEach(available) { option in
                            if let metric = HealthTileSession.Metric(rawValue:option.metric) {
                                Button(metric.name) { show(option,metric:metric) }
                                    .accessibilityIdentifier("health-tile-" + metric.rawValue)
                            }
                        }
                    }
                    .disabled(!foreground)
                    .accessibilityIdentifier("health-tile-select")
                }
            } else {
                Text(ccText("Enable a matching health view and allow a metric in Area Settings.",
                            "请在领域设置中启用对应的健康页面并允许查看一项指标。"))
                    .foregroundStyle(DesktopSecondary())
            }
            if online && destination != nil {
                Button(L10n.text("Open view")) {
                    session.clear()
                    guard (try? client.visibleWidget(matching:binding)) != nil else { return }
                    _ = navigate(provider)
                }
                .accessibilityIdentifier("health-tile-open")
            }
        }
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { session.clear() }
        }
        .onChange(of:available) { session.clear() }
        .onChange(of:client.widgetRevision) { session.clear() }
        .healthPrivacy(workspace:workspace,client:client,binding:binding,expires:session.deadline) { session.clear() }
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
        case .average: ccText("Hide reading", "隐藏读数")
        default: ccText("Back to metrics", "返回指标选择")
        }
    }

    @ViewBuilder private func reading(_ result: HealthTileSession.Result, metric: HealthTileSession.Metric) -> some View {
        switch result {
        case .loading: ProgressView().controlSize(.small).accessibilityLabel(metric.name)
        case .empty: Text(ccText("No measured days in the last 7 days.", "近 7 天没有可用的测量数据。"))
        case .offline: Text(ExternalServiceState.offline.message)
        case .denied: Text(ccText("Check access to this metric in Area Settings.",
                                  "请在领域设置中检查此项指标的查看权限。"))
        case .timedOut: Text(ccText("Reading timed out.", "读取超时。"))
        case .rateLimited: Text(ccText("Request limit reached. Try again later.", "已达到请求上限，请稍后再试。"))
        case .unavailable: Text(ccText("Reading unavailable. Check access in the view.", "读数不可用，请打开页面检查访问权限。"))
        case let .average(value,days,partial,fetched):
            NativeReportLine {
                Text(verbatim:formatted(value,metric:metric)).desktopUIFont(.title2,weight:.semibold).monospacedDigit()
                Text(ccText("Daily average", "日均值")).desktopUIFont(.callout)
            }
            let time = fetched.formatted(.dateTime.locale(L10n.locale).hour().minute())
            NativeReportLine {
                Text(ccText("Measured days \(days)/7", "有效天数 \(days)/7"))
                Text(ccText("Updated \(time)", "更新于 \(time)"))
            }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if partial { Text(ccText("Partial data", "部分数据")).foregroundStyle(DesktopWarning()) }
        }
    }

    private func formatted(_ value: Double, metric: HealthTileSession.Metric) -> String {
        if metric == .weight {
            return value.formatted(.number.locale(L10n.locale).precision(.fractionLength(0...2))) + ccText(" kg"," 千克")
        }
        return Duration.seconds(value).formatted(.units(allowed:[.hours,.minutes,.seconds],
                                                         width:.abbreviated, maximumUnitCount:2).locale(L10n.locale))
    }
}

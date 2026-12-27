import AidesCore
import SwiftUI

struct HealthReview: View {
    let workspace: Workspace
    let client: ComponentClient
    let selected: ComponentJSON
    let configure: () -> Void
    @ViewState private var presented = false

    var body: some View {
        if let item = client.members.first(where: { $0["id"] == selected["installation"] }),
           item["manifest"]?.fieldID == "health", client.canUseComponents(for: item), client.project == nil,
           client.chatProject == nil, !workspace.isPreview {
            let choices = HealthReviewChoice.candidates(client, item: item)
            VStack(alignment: .leading, spacing: 6) {
                NativeReportLine {
                    Button { presented = true } label: {
                        Label(ccText("Review health", "健康回顾"), systemImage: "chart.bar.xaxis")
                    }.buttonStyle(.desktopFlatProminent).disabled(choices.isEmpty).accessibilityIdentifier("health-review")
                    Button(ccText("Manage sources…", "管理来源…"), action: configure)
                }
                if choices.isEmpty {
                    Text(ccText("Connect a source and allow at least one health metric in this Area.",
                                "请连接来源，并在此领域允许至少一项健康指标。")).foregroundStyle(DesktopSecondary())
                }
            }
            .buttonStyle(.desktopFlat)
            .sheet(isPresented: $presented) {
                HealthReviewSheet(workspace: workspace, client: client, page: selected, item: item,
                                  choices: choices) { presented = false }
            }
            .onChange(of: choices) { presented = false }
        }
    }
}

struct HealthReviewFilter: Equatable {
    var metric = "sleep"
    var primary = ""
    var secondary = ""
    var period = 7
    var through = Date.now
    var from = CivilDate.calendar.date(byAdding: .day, value: -6, to: .now) ?? .now
    var unit = "kg"
    var origin = "both"
    var heartRate = false

    var days: Int {
        if period > 0 { return period }
        let calendar = CivilDate.calendar
        let first = calendar.startOfDay(for: from)
        let last = calendar.startOfDay(for: through)
        return (calendar.dateComponents([.day], from: first, to: last).day ?? -1) + 1
    }

    func selection(_ choices: [HealthReviewChoice]) -> [HealthReviewChoice] {
        guard let first = choices.first(where: { $0.id == primary && $0.metric == metric }) else { return [] }
        if secondary.isEmpty { return [first] }
        guard let next = choices.first(where: { $0.id == secondary && $0.metric == metric }),
              first.provider != next.provider else { return [] }
        return [first, next]
    }
}

private struct HealthReviewSheet: View {
    let workspace: Workspace
    let client: ComponentClient
    let page: ComponentJSON
    let item: ComponentJSON
    let choices: [HealthReviewChoice]
    let finish: () -> Void
    @Environment(\.appearsActive) private var active
    @Environment(\.desktopPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @ViewState private var filter = HealthReviewFilter()
    @ViewState private var ticket: UUID?
    @ViewState private var deadline: Date?
    @ViewState private var report: ComponentJSON?
    @ViewState private var reviewed: HealthReviewFilter?
    @ViewState private var failure: String?

    private var current: Bool {
        active && phase == .active && ChatSession(workspace) != nil &&
            HealthReviewChoice.candidates(client, item: item) == choices && client.bindings.contains(page)
    }
    private var selected: [HealthReviewChoice] { filter.selection(choices) }
    private var primary: [HealthReviewChoice] { choices.filter { $0.metric == filter.metric } }
    private var secondary: [HealthReviewChoice] {
        guard let first = primary.first(where: { $0.id == filter.primary }) else { return [] }
        return primary.filter { $0.provider != first.provider }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(ccText("Review health", "健康回顾")).desktopUIFont(.title2, weight: .semibold)
                Spacer()
                Button(L10n.text("Done"), action: close).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(ccText("For personal review on this workspace host and authorized device. No saved copy or AI access. Close this sheet to discard readings and summaries.",
                                "仅供本人在工作区主机和授权设备上回顾。不保存副本，不交给 AI。关闭后清除读数和汇总。"))
                        .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                    metricControls
                    periodControls
                    actions
                    if let failure { Text(verbatim: failure).foregroundStyle(DesktopWarning()) }
                    if current, reviewed == filter, let report, let deadline, deadline > .now {
                        Text(ccText("Readings hidden at ", "读数将隐藏于 ") +
                             deadline.formatted(.dateTime.locale(L10n.locale).hour().minute().second()))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        Divider()
                        HealthReviewResult(report: report, choices: selected)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 720, minHeight: 400, idealHeight: 650)
        .background(palette.surface.color)
        .buttonStyle(.desktopFlat)
        .onAppear {
            if !choices.contains(where: { $0.metric == "sleep" }) { filter.metric = choices.first?.metric ?? "sleep" }
        }
        .onChange(of: filter.metric) {
            filter.primary = ""
            filter.secondary = ""
        }
        .onChange(of: filter.primary) { filter.secondary = ""; filter.heartRate = false }
        .onChange(of: filter.secondary) { filter.heartRate = false }
        .onChange(of: filter) { clear() }
        .task(id: ticket) { if let ticket { await load(ticket) } }
        .healthPrivacy(workspace: workspace, client: client, binding: page, expires: deadline) { clear() }
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace)) { close() }
    }

    private func close() {
        clear()
        finish()
    }

    @ViewBuilder private var metricControls: some View {
        let metrics = [HealthTileSession.Metric.sleep, .activity, .weight].filter { metric in
            choices.contains { $0.metric == metric.rawValue }
        }
        DesktopPicker(ccText("Metric", "指标"), selection: $filter.metric,
                      options: metrics.map { DesktopOption($0.rawValue, $0.name) })
        DesktopPicker(ccText("Primary account", "主账户"), selection: $filter.primary,
                      options: [.init("", ccText("Choose an account", "选择账户"))] +
                          primary.map { DesktopOption($0.id, $0.label) })
        if !secondary.isEmpty {
            DesktopPicker(ccText("Compare separately", "并列查看"), selection: $filter.secondary,
                          options: [.init("", ccText("None", "无"))] +
                              secondary.map { DesktopOption($0.id, $0.label) })
        }
        if filter.metric == "weight" {
            DesktopPicker(ccText("Unit", "单位"), selection: $filter.unit,
                          options: [.init("kg", "kg"), .init("lb", "lb")])
            DesktopPicker(ccText("Origin", "来源"), selection: $filter.origin, options: [
                .init("both", ccText("Scale and manual", "体重秤与手填")),
                .init("scale", ccText("Scale", "体重秤")),
                .init("manual", ccText("Manual", "手填"))
            ])
        }
        if filter.metric == "activity", selected.contains(where: { $0.provider == "polar" }) {
            Toggle(ccText("Include Polar training heart rate (bpm)", "显示 Polar 训练平均心率（次/分）"),
                   isOn: $filter.heartRate).toggleStyle(.switch)
        }
    }

    @ViewBuilder private var periodControls: some View {
        DesktopPicker(ccText("Period", "区间"), selection: $filter.period, options: [
            .init(7, ccText("7 days", "7 天")),
            .init(30, ccText("30 days", "30 天")),
            .init(0, ccText("Custom", "自定"))
        ])
        if filter.period == 0 {
            DatePicker(ccText("From", "开始"), selection: $filter.from, in: ...Date.now, displayedComponents: .date)
        }
        DatePicker(ccText("Through", "截至"), selection: $filter.through, in: ...Date.now, displayedComponents: .date)
        if !(1...90).contains(filter.days) {
            Text(ccText("Choose 1 to 90 days.", "请选择 1 到 90 天。"))
        } else {
            Text(ccText("Includes the end date. Compares the preceding period of the same length. Sources are never added together.",
                        "包含结束日，并对照此前等长区间。不同来源分别统计。"))
                .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        NativeReportLine {
            Button(failure != nil ? ccText("Try again", "重试") :
                    report == nil ? ccText("Run report", "生成报告") : ccText("Refresh", "刷新")) {
                clear()
                deadline = .now.addingTimeInterval(180)
                ticket = UUID()
            }
            .buttonStyle(.desktopFlatProminent)
            .accessibilityIdentifier("health-run-report")
            .disabled(!current || ticket != nil || selected.isEmpty || !(1...90).contains(filter.days))
            if ticket != nil { ProgressView().controlSize(.small) }
            if report != nil || ticket != nil {
                Button(ccText("Clear", "清除")) { clear() }.accessibilityIdentifier("health-clear")
            }
        }
    }

    private func clear() {
        ticket = nil
        deadline = nil
        report = nil
        reviewed = nil
        failure = nil
    }

    private func load(_ id: UUID) async {
        let inputs = filter
        let sources = selected
        guard ticket == id, !Task.isCancelled else { return }
        guard current, !sources.isEmpty else { clear(); return }
        do {
            let value = try await HealthReviewChoice.read(client, item: item, selected: sources, days: inputs.days,
                through: inputs.through, unit: inputs.unit, origin: inputs.origin, heartRate: inputs.heartRate)
            try Task.checkCancellation()
            guard ticket == id, current, inputs == filter, value["metric"] == .string(inputs.metric),
                  let expires = value["expires"]?.intValue, value.items("columns").count == sources.count,
                  zip(value.items("columns"), sources).allSatisfy({ $0.0.text("source") == $0.1.source })
            else { throw ServerError.invalidResponse }
            let end = Date(timeIntervalSince1970: Double(expires))
            let limits = sources.flatMap {
                [$0.page["expires"]?.intValue, $0.connector["expires"]?.intValue,
                 client.accountExpiry(for: $0.connector)].compactMap { $0 }
            }
            deadline = limits.reduce(min(end, .now.addingTimeInterval(300))) {
                min($0, Date(timeIntervalSince1970: Double($1)))
            }
            reviewed = inputs
            report = value
            ticket = nil
        } catch {
            if ticket == id && !Task.isCancelled {
                clear()
                failure = ExternalServiceState.classify(error)?.message ??
                    ccText("Check access and connectivity, or try a shorter period.",
                           "请检查授权和连接，或缩短查询区间重试。")
            }
        }
    }
}

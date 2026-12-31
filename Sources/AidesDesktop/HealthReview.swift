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
                        Label(L10n.text("Review health"), systemImage: "chart.bar.xaxis")
                    }.buttonStyle(.desktopFlatProminent).disabled(choices.isEmpty).accessibilityIdentifier("health-review")
                    Button(L10n.text("Manage sources…"), action: configure)
                }
                if choices.isEmpty {
                    Text(L10n.text("Connect a source and allow at least one health metric in this Area.")).foregroundStyle(DesktopSecondary())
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
                Text(L10n.text("Review health")).desktopUIFont(.title2, weight: .semibold)
                Spacer()
                Button(L10n.text("Done"), action: close).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("For personal review on this workspace host and authorized device. No saved copy or AI access. Close this sheet to discard readings and summaries."))
                        .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                    metricControls
                    periodControls
                    actions
                    if let failure { Text(verbatim: failure).foregroundStyle(DesktopWarning()) }
                    if current, reviewed == filter, let report, let deadline, deadline > .now {
                        Text(L10n.text("Readings hidden at ") +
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
        DesktopPicker(L10n.text("Metric"), selection: $filter.metric,
                      options: metrics.map { DesktopOption($0.rawValue, $0.name) })
        DesktopPicker(L10n.text("Primary account"), selection: $filter.primary,
                      options: [.init("", L10n.text("Choose an account"))] +
                          primary.map { DesktopOption($0.id, $0.label) })
        if !secondary.isEmpty {
            DesktopPicker(L10n.text("Compare separately"), selection: $filter.secondary,
                          options: [.init("", L10n.text("None"))] +
                              secondary.map { DesktopOption($0.id, $0.label) })
        }
        if filter.metric == "weight" {
            DesktopPicker(L10n.text("Unit"), selection: $filter.unit,
                          options: [.init("kg", "kg"), .init("lb", "lb")])
            DesktopPicker(L10n.text("Origin"), selection: $filter.origin, options: [
                .init("both", L10n.text("Scale and manual")),
                .init("scale", L10n.text("Scale")),
                .init("manual", L10n.text("Manual", id: "healthReview.manual"))
            ])
        }
        if filter.metric == "activity", selected.contains(where: { $0.provider == "polar" }) {
            Toggle(L10n.text("Include Polar training heart rate (bpm)"),
                   isOn: $filter.heartRate).toggleStyle(.switch)
        }
    }

    @ViewBuilder private var periodControls: some View {
        DesktopPicker(L10n.text("Period"), selection: $filter.period, options: [
            .init(7, L10n.text("7 days")),
            .init(30, L10n.text("30 days")),
            .init(0, L10n.text("Custom"))
        ])
        if filter.period == 0 {
            DatePicker(L10n.text("From", id: "healthReview.from"), selection: $filter.from, in: ...Date.now, displayedComponents: .date)
        }
        DatePicker(L10n.text("Through"), selection: $filter.through, in: ...Date.now, displayedComponents: .date)
        if !(1...90).contains(filter.days) {
            Text(L10n.text("Choose 1 to 90 days."))
        } else {
            Text(L10n.text("Includes the end date. Compares the preceding period of the same length. Sources are never added together."))
                .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        NativeReportLine {
            Button(failure != nil ? L10n.text("Try again") :
                    report == nil ? L10n.text("Run report", id: "healthReview.runReport") : L10n.text("Refresh")) {
                clear()
                deadline = .now.addingTimeInterval(180)
                ticket = UUID()
            }
            .buttonStyle(.desktopFlatProminent)
            .accessibilityIdentifier("health-run-report")
            .disabled(!current || ticket != nil || selected.isEmpty || !(1...90).contains(filter.days))
            if ticket != nil { ProgressView().controlSize(.small) }
            if report != nil || ticket != nil {
                Button(L10n.text("Clear")) { clear() }.accessibilityIdentifier("health-clear")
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
                    L10n.text("Check access and connectivity, or try a shorter period.")
            }
        }
    }
}

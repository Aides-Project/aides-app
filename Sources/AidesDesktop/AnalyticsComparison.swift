import AidesCore
import SwiftUI

/// Independent native selectors. Neither page can read the other page's
/// values, infer a match by name or trigger a comparison on its own.
struct AnalyticsComparison: View {
    let client: ComponentClient
    let selected: ComponentJSON
    let configure: () -> Void
    @ViewState private var presented = false

    var body: some View {
        if let item = client.members.first(where: { $0["id"] == selected["installation"] }),
           item["manifest"]?.fieldID == "website-analytics", item.canJoinArea, client.canUseComponents(for: item),
           client.project == nil, client.chatProject == nil {
            let choices = AnalyticsChoice.candidates(client, item: item)
            NativeReportLine {
                Button { presented = true } label: {
                    Label(L10n.text("Compare periods"), systemImage: "chart.bar.xaxis")
                }
                .disabled(choices.isEmpty)
                .accessibilityIdentifier("website-comparison")
                Button(L10n.text("Manage sources…"), action: configure)
            }
            .buttonStyle(.desktopFlat)
            .sheet(isPresented: $presented) {
                AnalyticsComparisonSheet(client: client, item: item, choices: choices) { presented = false }
            }
            .onChange(of: choices) { presented = false }
            if choices.isEmpty {
                Text(L10n.text("Check report access for a property or site in Manage sources."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
    }
}

extension AnalyticsChoice {
    @MainActor static func candidates(_ client: ComponentClient, item: ComponentJSON) -> [Self] {
        guard item.canJoinArea, client.members.contains(item), client.canUseComponents(for: item) else { return [] }
        var choices = [Self]()
        for page in client.pages("view") where page["installation"] == item["id"] {
            guard let connector = client.bindings.first(where: { $0["id"] == page["connector"] }),
                  ["ga4", "searchconsole"].contains(connector.text("entry")),
                  !connector.text("connection").isEmpty, connector.items("projects").isEmpty,
                  let definition = item["connectors"]?[connector.text("entry")],
                  let policy = ComponentDataPurposeSelection(connector: definition, draft: connector),
                  let op = policy.operations.first(where: { $0.fieldID == "report" }),
                  policy.limit(for: op).contains(.display) else { continue }
            guard !client.pagePresentation(page).needsReview,
                  let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
                  account["serviceOperations"] == nil || account.strings("serviceOperations").contains("report"),
                  connector["availableOperations"] == nil || connector.strings("availableOperations").contains("report")
            else { continue }
            let title = client.reportAccount(account)
            for resource in policy.resources where policy.choices(for: resource).contains(.display) {
                if let configured = page["configuration"]?["resource"],
                   configured.stringValue?.utf8.elementsEqual(resource.utf8) != true { continue }
                choices.append(Self(page: page, connector: connector, resource: resource,
                                    label: "\(resource) (\(title))",
                                    accountExpiry: client.accountExpiry(for: connector)))
            }
        }
        return choices
    }
}

private struct AnalyticsComparisonSheet: View {
    let client: ComponentClient
    let item: ComponentJSON
    let choices: [AnalyticsChoice]
    let finish: () -> Void
    @ViewState private var property = ""
    @ViewState private var site = ""
    @ViewState private var days = 7
    @ViewState private var end = CivilDate.calendar.date(byAdding: .day, value: -3, to: Date.now) ?? .now
    @ViewState private var ticket: UUID?
    @ViewState private var report: AnalyticsComparisonDisplay?
    @ViewState private var message: String?
    @ViewState private var loading = false

    private var selected: [AnalyticsChoice] {
        choices.filter { $0.id == ($0.source == "ga4" ? property : site) }
    }

    private var current: Bool {
        client.members.contains(item) && AnalyticsChoice.candidates(client, item: item) == choices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("Website trends")).desktopUIFont(.title2, weight: .semibold)
                Spacer()
                Button(L10n.text("Done"), action: finish).keyboardShortcut(.cancelAction)
            }
            if current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L10n.text("Choose one source or pair a property with a site. Sessions and clicks measure different events. Each period uses the source’s own time zone."))
                            .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                        picker("GA4", source: "ga4", value: $property)
                        picker("Search Console", source: "searchconsole", value: $site)
                        ViewThatFits(in: .horizontal) {
                            HStack { filters }
                            VStack(alignment: .leading) { filters }
                        }
                        if let message { Text(verbatim: message).foregroundStyle(DesktopSecondary()) }
                        if let value = report?.visible(at: .now) {
                            AnalyticsComparisonResult(report: value)
                        }
                    }
                }
            } else {
                Text(L10n.text("Access changed. Reopen the comparison."))
            }
        }
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .padding(20)
        .frame(minWidth: 440, idealWidth: 720, minHeight: 420, idealHeight: 520, alignment: .topLeading)
        .modalBackdropDismiss { finish() }
        .onChange(of: property) { clear() }
        .onChange(of: site) { clear() }
        .onChange(of: days) { clear() }
        .onChange(of: end) { clear() }
        .onDisappear { clear() }
        .task(id: ticket) {
            if let ticket { await load(ticket) }
        }
    }

    private func picker(_ label: String, source: String, value: Binding<String>) -> some View {
        let rows = choices.filter { $0.source == source }
        return DesktopPicker(label, selection: value, options: [
            DesktopOption("", rows.isEmpty ? L10n.text("No access") : L10n.text("Not selected", id: "analyticsComparison.notSelected"))
        ] + rows.map { DesktopOption($0.id, $0.label) })
        .disabled(rows.isEmpty)
        .help(rows.first { $0.id == value.wrappedValue }?.label ?? label)
    }

    @ViewBuilder private var filters: some View {
        DesktopPicker(L10n.text("Days per period"), selection: $days,
                      options: [7, 14, 28].map { DesktopOption($0, String($0)) }).fixedSize()
        DatePicker(L10n.text("Through"), selection: $end,
                   in: (CivilDate.calendar.date(byAdding: .day, value: -365, to: Date.now) ?? .now)...Date.now,
                   displayedComponents: .date).fixedSize()
        Button(L10n.text("Run report", id: "analyticsComparison.runReport")) { clear(); ticket = UUID() }
            .buttonStyle(.desktopFlatProminent)
            .disabled(loading || selected.isEmpty)
        if loading { ProgressView().controlSize(.small) }
    }

    private func clear() {
        ticket = nil
        loading = false
        message = nil
        report = nil
    }

    private func load(_ key: UUID) async {
        guard ticket == key, !selected.isEmpty, current else { return }
        guard let workspace = client.catalog?["workspaceID"], let area = client.area, let generation = item["generation"] else {
            clear()
            message = L10n.text("Reload the source and reopen the comparison.")
            return
        }
        loading = true
        let sources = selected.reduce(into: [String:ComponentJSON]()) { $0[$1.source] = $1.selection }
        do {
            let result = try await client.request("websiteComparison", [
                "workspaceID": workspace, "area": .string(area.uuidString), "generation": generation,
                "installation": .string(item.fieldID), "days": .number(Double(days)), "sources": .object(sources),
                "endDate": .string(CivilDate.key(end)), "hostCapabilities": HostCapability.advertisement,
                "presentationVersions": .array(NativePresentation.supported.map { .number(Double($0)) })
            ])
            try Task.checkCancellation()
            guard key == ticket, current else { return }
            loading = false
            guard let display = AnalyticsComparisonDisplay(result, selected: selected) else {
                clear()
                message = L10n.text("Could not verify the report. Check source access and try again.")
                return
            }
            let seconds = display.expires.timeIntervalSinceNow
            if seconds > 0 {
                report = display
                try await Task.sleep(for: .seconds(seconds))
            }
            guard key == ticket, !Task.isCancelled else { return }
            clear()
            message = L10n.text("Display expired. Run the report again.")
        } catch {
            guard key == ticket, !Task.isCancelled else { return }
            clear()
            message = ExternalServiceState.classify(error)?.message ??
                L10n.text("Check access and the connection, then try again.")
        }
    }
}

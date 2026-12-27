import AidesCore
import SwiftUI

/// This entry lives outside the component page. Opening the sheet is an
/// explicit request to read the other active sources in the same installation.
struct AgendaPicker: View {
    let client: ComponentClient
    let selected: ComponentJSON
    let configure: () -> Void
    let open: (String) -> Void
    @ViewState private var presented = false

    var body: some View {
        let choices = AgendaSource.candidates(client, from: selected)
        if let current = choices.first {
            ViewThatFits(in: .horizontal) {
                HStack { menu(current, choices); controls }
                VStack(alignment: .leading) { menu(current, choices); controls }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
            .sheet(isPresented: $presented) {
                AgendaSheet(client: client, current: current, sources: choices) { target in
                    presented = false
                    if let target, current.current(in: client), target.current(in: client) { open(target.id) }
                }
            }
            .onChange(of: choices) { presented = false }
            .accessibilityIdentifier("agenda-picker")
        }
    }

    private func menu(_ current: AgendaSource, _ choices: [AgendaSource]) -> some View {
        let selection = Binding(get: { current.id }, set: { id in
            guard let source = choices.first(where: { $0.id == id }),
                  source.current(in: client), current.current(in: client) else { return }
            open(source.id)
        })
        return DesktopPicker(L10n.text("Source"), selection: selection,
                             options: choices.map { source in
                                 let lines = source.label.split(separator: "\n").map(String.init)
                                 let scope = lines.dropFirst().joined(separator: ", ")
                                 return DesktopOption(source.id, scope.isEmpty ? source.label : scope,
                                     detail: scope.isEmpty ? nil : lines.first)
                             }, showsLabel: false, allowsReselection: true)
            .frame(maxWidth: 360, alignment: .leading)
            .help(current.label)
    }

    private var controls: some View {
        HStack {
            Button { presented = true } label: {
                Label(L10n.text("All sources"), systemImage: "calendar.day.timeline.left")
            }
            .accessibilityIdentifier("agenda-all-sources")
            Button(L10n.text("Connect another source…"), action: configure)
        }.buttonStyle(.desktopFlat)
    }
}

private struct AgendaSheet: View {
    let client: ComponentClient
    let current: AgendaSource
    let sources: [AgendaSource]
    let finish: (AgendaSource?) -> Void
    @ViewState private var day = Date.now
    @ViewState private var filter = AgendaFilter.week
    @ViewState private var refresh = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("All sources")).desktopUIFont(.title2, weight: .semibold)
                Spacer()
                Button(L10n.text("Reload")) { refresh = UUID() }
                Button(L10n.text("Done")) { finish(nil) }.keyboardShortcut(.cancelAction)
            }
            Text(L10n.text("This view is read only. Open a source to review or edit an item."))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
            if current.provider.isTask {
                DesktopPicker(L10n.text("Task filters"), selection: $filter,
                              options: AgendaFilter.allCases.map { .init($0, $0.title) })
            }
            if filter == .week {
                HStack {
                    Button { shift(-7) } label: { Label(L10n.text("Previous week"), systemImage: "chevron.left") }
                        .labelStyle(.iconOnly).help(L10n.text("Previous week"))
                    Button(L10n.text("Today")) { day = .now }
                    Button { shift(7) } label: { Label(L10n.text("Next week"), systemImage: "chevron.right") }
                        .labelStyle(.iconOnly).help(L10n.text("Next week"))
                    DatePicker(L10n.text("Start date"), selection: $day, displayedComponents: .date)
                        .labelsHidden().desktopSelectionControl()
                }
            }
            if AgendaSource.candidates(client, from: current.binding) == sources {
                AgendaRows(client: client, sources: sources, day: day, filter: filter, open: finish)
                    .id(Query(day: CivilDate.key(day), filter: filter, token: refresh, zone: TimeZone.current.identifier,
                              locale: L10n.locale.identifier))
            } else {
                Text(L10n.text("Review access")).foregroundStyle(DesktopSecondary())
            }
        }
        .buttonStyle(.desktopFlat)
        .padding(20)
        .frame(minWidth: 440, idealWidth: 650, minHeight: 400, idealHeight: 570, alignment: .topLeading)
        .accessibilityIdentifier("agenda-sheet")
        .modalBackdropDismiss { finish(nil) }
        // Account and connector expiry invalidate the client epoch earlier.
        // Expire even an idle, still-authorized display at the purpose ceiling.
        .task {
            do { try await Task.sleep(for: .seconds(86_400)) } catch { return }
            if !Task.isCancelled { finish(nil) }
        }
    }

    private struct Query: Hashable {
        let day: String
        let filter: AgendaFilter
        let token: UUID
        let zone: String
        let locale: String
    }

    private func shift(_ delta: Int) {
        day = CivilDate.calendar.date(byAdding: .day, value: delta, to: day) ?? day
    }
}

private struct AgendaRows: View {
    let client: ComponentClient
    let sources: [AgendaSource]
    let day: Date
    let filter: AgendaFilter
    let open: (AgendaSource) -> Void
    @ViewState private var rows = [String: [AgendaWeek.Entry]]()
    @ViewState private var notices = [String: String]()
    @ViewState private var retries = [String: Int]()

    var body: some View {
        let week = AgendaWeek(start: day, filter: filter)
        let grouped = Dictionary(grouping: rows.values.joined(), by: { $0.id.day })
        let days = filter == .week ? week.days.map(Optional.some) : grouped.keys.sorted { a, b in
            (a ?? .distantFuture) < (b ?? .distantFuture)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(sources) { source in
                    sourceStatus(source).task(id: retries[source.id]) { await load(source, week: week) }
                }
                if grouped.isEmpty && notices.isEmpty && rows.count == sources.count {
                    Text(L10n.text("No matching items in the loaded sources.")).foregroundStyle(DesktopSecondary())
                }
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(days, id: \.self) { day in
                        Divider()
                        let title = day?.formatted(.dateTime.year().month().day().weekday(.wide).locale(L10n.locale))
                        Text(title ?? L10n.text("No deadline")).desktopUIFont(.headline)
                            .accessibilityAddTraits(.isHeader)
                        let entries = (grouped[day] ?? []).sorted {
                            ($0.sort ?? .distantPast, $0.title, $0.id.page) < ($1.sort ?? .distantPast, $1.title, $1.id.page)
                        }
                        ForEach(entries) { entry in
                            if let source = sources.first(where: { $0.id == entry.id.page }) {
                                row(entry, source)
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
        .onDisappear { rows = [:]; notices = [:] }
    }

    private func sourceStatus(_ source: AgendaSource) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(source.label) { open(source) }.desktopLink()
                Spacer()
                if rows[source.id] == nil && notices[source.id] == nil {
                    ProgressView().controlSize(.small)
                } else if source.readable {
                    Button(L10n.text("Reload")) {
                        rows[source.id] = nil
                        notices[source.id] = nil
                        retries[source.id, default: 0] += 1
                    }
                    .accessibilityLabel(L10n.text("Reload") + ", " + source.label)
                }
            }
            if let notice = notices[source.id] {
                Text(notice).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
            }
        }
    }

    private func row(_ entry: AgendaWeek.Entry, _ source: AgendaSource) -> some View {
        Button { open(source) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.title).strikethrough(entry.completed)
                Text(verbatim: entry.detail).desktopUIFont(.callout)
                Label(source.label, systemImage: "arrow.up.forward")
                    .foregroundStyle(DesktopSecondary()).desktopUIFont(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.text("Open the original source"))
    }

    private func load(_ source: AgendaSource, week: AgendaWeek) async {
        guard source.readable else { notices[source.id] = L10n.text("Review access"); return }
        do {
            let result = try await source.load(client, start: day, filter: filter.request)
            var entries = [AgendaWeek.Entry]()
            var partial = result.partial
            for row in result.items {
                do { entries += try week.entries(row, from: source) }
                catch { partial = true }
            }
            guard !Task.isCancelled, source.current(in: client) else { return }
            rows[source.id] = entries
            notices[source.id] = partial ? L10n.text("Some results are incomplete.") : nil
        } catch {
            guard !Task.isCancelled, source.current(in: client) else { return }
            rows[source.id] = nil
            notices[source.id] = ExternalServiceState.operationError(error)
        }
    }
}

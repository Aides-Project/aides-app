import AidesCore
import SwiftUI

extension OperationDetails {
    func reviewedHomeEvent(workspace: UUID?, task: UUID, at date: Date) -> HomeEventReference? {
        guard let target = homeEvent, target.workspace == workspace, target.task == task,
              target.sequence == sequence, let row = componentReview,
              row["operationID"]?.stringValue.flatMap(UUID.init(uuidString:)) == target.receipt,
              row["digest"]?.stringValue == target.digest, control(at: date) == .review
        else { return nil }
        if target.linked != nil {
            guard let start = target.startsAt, start > date, let version = target.eventVersion, version > 0
            else { return nil }
        } else if target.startsAt != nil || target.eventVersion != nil { return nil }
        return target
    }
}

/// A relationship is chosen on the review itself. Its query and title stay
/// outside the conversation, composer, tool arguments and notification body.
struct HomeEventLinkPicker: View {
    let workspace: Workspace
    let target: HomeEventReference

    private struct Request {
        let id = UUID()
        let session: ChatSession
        let change: HomeEventChange.Change?
        let cursor: String?
    }

    @ViewState private var expanded = false
    @ViewState private var query = ""
    @ViewState private var result: HomeEventPage?
    @ViewState private var request: Request?
    @ViewState private var failure = false
    @ViewState private var updated: HomeEventReference?
    @FocusState private var focused: Bool

    private var current: HomeEventReference { updated ?? target }
    private var canSearch: Bool { (1...512).contains(query.trimmed.utf8.count) && request == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let date = current.startsAt {
                SettingsActions {
                    Label(L10n.text("Linked event"), systemImage: "calendar")
                    Text(date, format: .dateTime.year().month().day().hour().minute().timeZone())
                    Button(L10n.text("Unlink")) { begin(.unlink) }
                        .desktopLink()
                        .accessibilityIdentifier("home-event-unlink")
                }
            } else if expanded {
                search
            } else {
                Button(L10n.text("Link an event…")) {
                    expanded = true
                    focused = true
                }
                .desktopLink()
                .accessibilityIdentifier("home-event-pick")
            }
            if request != nil { ProgressView().controlSize(.small) }
            if failure {
                Text(L10n.text("Couldn’t verify this event or approval. Reopen the review and try again."))
                    .foregroundStyle(DesktopWarning())
            }
        }
        .disabled(workspace.isWorking || workspace.currentWorkspaceID != target.workspace || request != nil)
        .privacySensitive()
        .task(id: request?.id) {
            guard let request else { return }
            await send(request)
        }
        .onDisappear { reset() }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Choose the event this action is for. Home can flag an earlier start while approval is pending."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            HStack {
                TextField(L10n.text("Find a calendar event"), text: $query)
                    .textFieldStyle(.plain).desktopInput(.search)
                    .focused($focused)
                    .accessibilityIdentifier("home-event-query")
                    .onChange(of: query) { result = nil; failure = false }
                    .onSubmit { if canSearch { begin() } }
                Button(L10n.text("Search")) { begin() }.disabled(!canSearch)
                Button(L10n.text("Cancel")) { reset() }
            }
            if let result {
                if result.events.isEmpty && result.nextCursor == nil {
                    Text(L10n.text("No upcoming events with a start time on this page."))
                        .foregroundStyle(DesktopSecondary())
                }
                ForEach(result.events, id: \.source) { item in
                    if let owner = workspace.state.areas.first(where: { $0.id == item.source.area }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Divider()
                            Text(verbatim: item.title).fontWeight(.medium)
                            Text(verbatim: SidebarName.area(owner, in: workspace.state.areas) + " › " + item.calendar)
                                .foregroundStyle(DesktopSecondary())
                            if item.source.localOnly {
                                Label(L10n.text("Local only"), systemImage: "lock")
                                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                            let start = item.startsAt.formatted(.dateTime.year().month().day().hour().minute().timeZone().locale(L10n.locale))
                            Text(verbatim: start)
                            Button(L10n.text("Link this event")) { begin(.link(item.source)) }
                                .desktopLink()
                                .accessibilityHint(Text(verbatim: L10n.text(
                                    "\(item.title), \(item.calendar), \(start)", id: "homeEventLinkPicker.eventHint")))
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
                if let cursor = result.nextCursor {
                    Button(L10n.text("Next results")) { begin(cursor: cursor) }.desktopLink()
                }
            }
        }
        .onExitCommand { reset() }
    }

    private func begin(_ change: HomeEventChange.Change? = nil, cursor: String? = nil) {
        guard request == nil, let session = ChatSession(workspace), workspace.currentWorkspaceID == target.workspace
        else { return }
        failure = false
        request = Request(session: session, change: change, cursor: cursor)
    }

    private func reset() {
        request = nil
        expanded = false
        result = nil
        failure = false
        query = ""
    }

    private func send(_ job: Request) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && request?.id == job.id && ChatSession(workspace) == job.session &&
                workspace.currentWorkspaceID == target.workspace
        }
        guard isCurrent() else { return }
        defer { if request?.id == job.id { request = nil } }
        do {
            let client = try workspace.authenticated()
            if let change = job.change {
                let input = HomeEventChange(target: current, change: change)
                let value: HomeEventReference = try await client.post(["home", "events", "link"], body: input)
                guard isCurrent(), value.workspace == current.workspace, value.task == current.task,
                      value.receipt == current.receipt, value.digest == current.digest,
                      value.sequence == current.sequence else { return }
                updated = value
                reset()
            } else {
                let input = HomeEventSearch(target: current, query: query.trimmed, cursor: job.cursor)
                let page: HomeEventPage = try await client.post(["home", "events", "search"], body: input)
                guard isCurrent(), input.query == query.trimmed else { return }
                guard page.events.count <= 40, page.events.allSatisfy({
                    $0.source.workspace == current.workspace && $0.source.kind == .record &&
                    WorkspaceLookup.wellFormed($0.source) && WorkspaceLookup.owns($0.source, in: workspace.state)
                }) else { throw ServerError.invalidResponse }
                result = page
            }
        } catch {
            guard isCurrent() else { return }
            result = nil
            failure = true
        }
    }
}

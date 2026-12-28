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
                    Label(ccText("Linked event", "关联日程"), systemImage: "calendar")
                    Text(date, format: .dateTime.year().month().day().hour().minute().timeZone())
                    Button(ccText("Unlink", "取消关联")) { begin(.unlink) }
                        .desktopLink()
                        .accessibilityIdentifier("home-event-unlink")
                }
            } else if expanded {
                search
            } else {
                Button(ccText("Link an event…", "关联日程…")) {
                    expanded = true
                    focused = true
                }
                .desktopLink()
                .accessibilityIdentifier("home-event-pick")
            }
            if request != nil { ProgressView().controlSize(.small) }
            if failure {
                Text(ccText("Couldn’t verify this event or approval. Reopen the review and try again.",
                            "无法核实日程或审批状态。请重新打开审批后再试。"))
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
            Text(ccText("Choose the event this action is for. Home can flag an earlier start while approval is pending.",
                        "选择这项操作对应的日程。等待审批期间，如果日程提前，首页会提示你。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            HStack {
                TextField(ccText("Find a calendar event", "搜索日程"), text: $query)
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
                    Text(ccText("No upcoming events with a start time on this page.", "本页没有已设开始时间的未来日程。"))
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
                            Text(item.startsAt, format: .dateTime.year().month().day().hour().minute().timeZone())
                            Button(ccText("Link this event", "关联此日程")) { begin(.link(item.source)) }
                                .desktopLink()
                                .accessibilityHint(Text(verbatim: [item.title, item.calendar,
                                    item.startsAt.formatted(.dateTime.year().month().day().hour().minute().timeZone())
                                ].joined(separator: ", ")))
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
                if let cursor = result.nextCursor {
                    Button(ccText("Next results", "下一页")) { begin(cursor: cursor) }.desktopLink()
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

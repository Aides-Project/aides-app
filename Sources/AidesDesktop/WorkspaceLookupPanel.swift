import AidesCore
import SwiftUI

/// A separate submit-only search field prevents local chat title searches or
/// partially composed text from being sent to a connected service.
struct WorkspaceLookupPanel: View {
    let workspace: Workspace
    let chat: Chat?
    let area: UUID?
    let close: () -> Void
    let openChat: (UUID) -> Void

    @ViewState private var draftID = UUID()
    @ViewState private var query = ""
    @ViewState private var areaFilter: UUID?
    @ViewState private var kindFilter: WorkspaceSourceKind?
    @ViewState private var retry = 0
    @ViewState private var loaded: Scope?
    @ViewState private var options: ContextOptions?

    private struct Scope: Equatable {
        let id: UUID
        let session: ChatSession
        let draft: UUID
        let area: UUID?
        let project: UUID?
        let revision: Int
        let retry: Int
    }

    private var draft: Chat {
        chat ?? Chat(title: "", role: .task, areaID: area, id: draftID)
    }

    private var scope: Scope? {
        guard let id = workspace.currentWorkspaceID, let session = ChatSession(workspace) else { return nil }
        return Scope(id: id, session: session, draft: draft.id, area: draft.areaID, project: draft.projectID,
                     revision: workspace.state.revision, retry: retry)
    }

    var body: some View {
        let request = scope
        VStack {
            if let request, request == loaded, let options, options.supportsWorkspaceSearch == true {
                WorkspaceLookupBrowser(workspace: workspace, id: request.id, draft: draft, composing: chat != nil,
                                       options: options, query: $query, current: { request == scope },
                                       close: close, openChat: openChat, area: $areaFilter, kind: $kindFilter)
            } else {
                VStack(spacing: 10) {
                    if request == nil {
                        Text(L10n.text("Connect to your workspace to search."))
                    } else if request != loaded {
                        ProgressView().controlSize(.small)
                    } else if options == nil {
                        Text(L10n.text("Couldn’t load workspace search."))
                        Button(L10n.text("Retry")) { retry += 1 }
                    } else {
                        Text(L10n.text("Update the App Server to search the entire workspace. Chat search is still available."))
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onExitCommand(perform: close)
            }
        }
        .padding(14)
        .buttonStyle(.desktopFlat)
        .task(id: request) {
            options = nil
            loaded = nil
            guard let request else { return }
            let response: ContextOptions? = try? await workspace.authenticated().post(
                ["context", "options"], body: OptionsRequest(draft))
            guard !Task.isCancelled, request == scope else { return }
            options = response
            loaded = request
        }
    }
}

private struct WorkspaceLookupBrowser: View {
    let workspace: Workspace
    let id: UUID
    let draft: Chat
    let composing: Bool
    let options: ContextOptions
    @Binding var query: String
    let current: () -> Bool
    let close: () -> Void
    let openChat: (UUID) -> Void

    // Filters outlive an options refresh. Never silently broaden a local
    // search to connected services after a workspace revision changes.
    @Binding var area: UUID?
    @Binding var kind: WorkspaceSourceKind?

    @Environment(\.desktopPalette) private var palette
    @FocusState private var focused: Bool
    @ViewState private var request: UUID?
    @ViewState private var page: WorkspaceSearchPage?
    @ViewState private var failure: WorkspaceLookupFailure?
    @ViewState private var selected: WorkspaceSource?
    @ViewState private var preview: WorkspaceSearchHit?
    @ViewState private var cursors: [String] = []

    private var hits: [WorkspaceSearchHit] { page?.hits ?? [] }
    private var missingArea: Bool { area != nil && !workspace.state.areas.contains { $0.id == area } }
    private var canSearch: Bool {
        !missingArea && !query.trimmed.isEmpty && query.trimmed.utf8.count <= 512 && request == nil
    }

    var body: some View {
        // Keep the actual list mounted behind the preview. A return must
        // restore the precise scroll offset without issuing a new search.
        VStack(spacing: 8) {
            controls
            Divider()
            results
        }
        .opacity(preview == nil ? 1 : 0)
        .disabled(preview != nil)
        .allowsHitTesting(preview == nil)
        .accessibilityHidden(preview != nil)
        .overlay {
            if let preview { previewPane(preview) }
        }
        .task {
            await Task.yield()
            if !Task.isCancelled, preview == nil { focused = true }
        }
        .onChange(of: query) { reset() }
        .onChange(of: area) { reset() }
        .onChange(of: kind) { reset() }
        .onExitCommand {
            if preview != nil { back() }
            else if request != nil { reset() }
            else { close() }
        }
        .task(id: request) {
            guard let token = request, current() else { return }
            await load(token)
        }
    }

    private func previewPane(_ hit: WorkspaceSearchHit) -> some View {
        VStack(spacing: 8) {
            Button { back() } label: {
                Label(L10n.text("Back to search results"), systemImage: "chevron.left")
            }.desktopLink().frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: hit.title).desktopUIFont(.headline)
                    WorkspaceSourceCaption(details: .init(hit.source, in: workspace.state), readOnly: true)
                    WorkspaceLookupPreview(workspace: workspace, source: hit.source, chat: draft) {
                        WorkspaceLookupActions(workspace: workspace, source: hit.source, draft: draft,
                                               composing: composing, options: options, current: current,
                                               close: close, openChat: openChat, backToResults: back)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
        }
    }

    private func load(_ token: UUID) async {
        let input = WorkspaceSearchRequest(workspace: id, draft: OptionsRequest(draft), query: query.trimmed,
                                           area: area, kind: kind, cursor: cursors.last)
        do {
            let response: WorkspaceSearchPage = try await workspace.authenticated().post(["context", "search"], body: input)
            guard !Task.isCancelled, current(), token == request,
                  input.query == query.trimmed, input.area == area, input.kind == kind else { return }
            request = nil
            guard response.hits.allSatisfy({ hit in
                hit.source.workspace == id && WorkspaceLookup.wellFormed(hit.source) &&
                    WorkspaceLookup.owns(hit.source, in: workspace.state) &&
                    (input.area == nil || input.area == hit.source.area) &&
                    (input.kind == nil || input.kind == hit.source.kind)
            }) else { failure = .changed; return }
            page = response
            selected = response.hits.first?.source
        } catch {
            guard !Task.isCancelled, current(), token == request else { return }
            request = nil
            failure = WorkspaceLookupFailure(error)
        }
    }

    private var controls: some View {
        VStack(spacing: 6) {
            HStack {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary())
                        .accessibilityHidden(true)
                    TextField(L10n.text("Search workspace"), text: $query)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .accessibilityIdentifier("workspace-search-input")
                        .onSubmit {
                            if let selected, let hit = hits.first(where: { $0.source == selected }) {
                                showPreview(hit)
                            } else if canSearch { search() }
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                            guard !hits.isEmpty, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                            else { return .ignored }
                            let index = hits.firstIndex { $0.source == selected } ?? 0
                            selected = hits[min(hits.count - 1, max(0, index + (key.key == .downArrow ? 1 : -1)))].source
                            return .handled
                        }
                    DesktopClearSearch(text: $query) { focused = true }
                }.desktopInput(.search).layoutPriority(1)
                if request == nil {
                    Button(L10n.text("Search")) { search() }.buttonStyle(.desktopFlatProminent)
                        .fixedSize().disabled(!canSearch)
                } else { Button(L10n.text("Cancel")) { reset() } }
            }
            HStack {
                DesktopPicker(L10n.text("Area"), selection: $area, options:
                    [DesktopOption<UUID?>(nil, L10n.text("All Areas"))] + workspace.state.areas.map {
                        DesktopOption<UUID?>($0.id, $0.name)
                    }, showsLabel: false)
                .accessibilityIdentifier("workspace-search-area")
                DesktopPicker(L10n.text("Source type"), selection: $kind, options:
                    [DesktopOption<WorkspaceSourceKind?>(nil, L10n.text("All sources"))] + WorkspaceSourceKind.allCases.map {
                        DesktopOption<WorkspaceSourceKind?>($0, $0.lookupTitle)
                    }, showsLabel: false)
                .accessibilityIdentifier("workspace-search-kind")
            }.frame(maxWidth: .infinity, alignment: .leading)
            if kind == nil || kind == .external {
                Text(ccText("Connected services may receive your search terms.", "已连接的服务可能会收到搜索词。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if missingArea {
                        Text(ccText("The selected Area is no longer available.", "所选领域已不可用。"))
                        clearOptions
                    } else if let page {
                        if page.hits.isEmpty {
                            if page.issues.isEmpty { Text(L10n.text("No matching sources.")) }
                            else { Text(ccText("The search was incomplete.", "搜索未能完整执行。")) }
                            clearOptions
                        } else if !page.issues.isEmpty {
                            Text(L10n.text("Only some results are available"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        ForEach(page.hits) { hit in
                            resultRow(hit).id(hit.source)
                        }
                        ForEach(Array(page.issues.enumerated()), id: \.offset) { _, issue in
                            issueRow(issue)
                        }
                        if !cursors.isEmpty || page.nextCursor != nil {
                            ViewThatFits(in: .horizontal) {
                                HStack { pagination(page) }.fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading) { pagination(page) }
                            }
                        }
                    } else if request != nil {
                        ProgressView().controlSize(.small)
                    } else if let failure {
                        Text(failure.explanation)
                        Button(L10n.text("Retry")) { search(failure == .changed ? [] : cursors) }
                        clearOptions
                    } else if query.trimmed.utf8.count > 512 {
                        Text(L10n.text("Shorten your search to 512 bytes or fewer."))
                    } else if area != nil || kind != nil {
                        clearOptions
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: selected) {
                if let selected, preview == nil { proxy.scrollTo(selected) }
            }
        }
    }

    private var clearOptions: some View {
        Button(area != nil || kind != nil ? ccText("Clear filters", "清除筛选") : L10n.text("Clear search")) {
            if area != nil || kind != nil {
                area = nil
                kind = nil
            } else { query = "" }
            focused = true
        }.desktopLink()
    }

    private func resultRow(_ hit: WorkspaceSearchHit) -> some View {
        let highlighted = hit.source == selected
        return Button { showPreview(hit) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: hit.title).desktopUIFont(.body, weight: .medium).lineLimit(2)
                    if !hit.excerpt.trimmed.isEmpty, hit.excerpt != hit.title {
                        Text(verbatim: hit.excerpt).desktopUIFont(.callout).lineLimit(2)
                    }
                    WorkspaceSourceCaption(details: .init(hit.source, in: workspace.state,
                                                          areaFilter: area, kindFilter: kind))
                }.frame(maxWidth: .infinity, alignment: .leading)
                if hit.source.kind == .message,
                   let index = workspace.turnSelections[draft.id]?.workspaceSources?.firstIndex(of: hit.source) {
                    Label("\(index + 1)", systemImage: "checkmark").desktopUIFont(.caption)
                        .accessibilityLabel(ccText("Selected message \(index + 1)", "已选第 \(index + 1) 条消息"))
                }
                Image(systemName: "chevron.right").desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            }.padding(9)
                .foregroundStyle(highlighted ? palette.selection.foreground : palette.text.color)
                .background(highlighted ? palette.selection.background : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect)
        }.buttonStyle(.plain)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            .accessibilityHint(ccText("Preview source", "预览来源"))
    }

    private func issueRow(_ issue: WorkspaceSearchIssue) -> some View {
        let owner = workspace.state.areas.first { $0.id == issue.area }?.name
        return VStack(alignment: .leading, spacing: 2) {
            if area == nil, let owner { Text(verbatim: owner).desktopUIFont(.caption) }
            if kind == nil { Text(issue.kind.lookupTitle).desktopUIFont(.callout, weight: .medium) }
            Label(issue.explanation, systemImage: "exclamationmark.circle")
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }.padding(.vertical, 4)
    }

    @ViewBuilder private func pagination(_ page: WorkspaceSearchPage) -> some View {
        if !cursors.isEmpty {
            Button(L10n.text("Previous page")) { search(Array(cursors.dropLast())) }
        }
        if let next = page.nextCursor {
            Button(L10n.text("Next page")) { search(cursors + [next]) }
        }
    }

    private func showPreview(_ hit: WorkspaceSearchHit) {
        guard current(), preview == nil, request == nil, hits.contains(hit) else { return }
        selected = hit.source
        focused = false
        preview = hit
    }

    private func search(_ path: [String] = []) {
        guard current(), canSearch else { return }
        reset()
        cursors = path
        request = UUID()
    }

    private func back() {
        preview = nil
        focused = true
    }

    private func reset() {
        request = nil
        page = nil
        failure = nil
        selected = nil
        preview = nil
        cursors = []
    }
}

private extension WorkspaceSearchIssue {
    var explanation: String {
        switch reason {
        case .offline: L10n.text("Offline")
        case .unauthorized: L10n.text("Access required")
        case .unsupported: L10n.text("Search isn’t supported")
        case .unavailable: L10n.text("Unavailable")
        case .partial: L10n.text("Only some results are available")
        }
    }
}

/// Errors must not disclose diagnostics from a connected service or present
/// an incomplete or unverified search as a successful empty result.
enum WorkspaceLookupFailure: Equatable {
    case timeout, changed, unavailable

    init(_ error: Error) {
        if (error as? URLError)?.code == .timedOut {
            self = .timeout
        } else if case let ServerError.response(status, _) = error {
            switch status {
            case 408, 504: self = .timeout
            case 409: self = .changed
            default: self = .unavailable
            }
        } else {
            self = .unavailable
        }
    }

    var explanation: String {
        switch self {
        case .timeout: ccText("Search timed out. Try again or narrow the search.", "搜索超时。请重试或缩小搜索范围。")
        case .changed: ccText("Results changed. Search again from the first page.", "搜索结果已变化，请从第一页重新搜索。")
        case .unavailable: L10n.text("Search failed. Check access and search again without sensitive information.")
        }
    }
}

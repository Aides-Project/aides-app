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
                                       close: close, openChat: openChat)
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

    @Environment(\.desktopPalette) private var palette
    @FocusState private var focused: Bool
    @ViewState private var area: UUID?
    @ViewState private var kind: WorkspaceSourceKind?
    @ViewState private var request: UUID?
    @ViewState private var page: WorkspaceSearchPage?
    @ViewState private var failed = false
    @ViewState private var selected: WorkspaceSource?
    @ViewState private var preview: WorkspaceSearchHit?
    @ViewState private var cursors: [String] = []

    private var hits: [WorkspaceSearchHit] { page?.hits ?? [] }
    private var canSearch: Bool { !query.trimmed.isEmpty && query.trimmed.utf8.count <= 512 && request == nil }

    var body: some View {
        VStack(spacing: 8) {
            if let preview {
                Button { back() } label: {
                    Label(L10n.text("Back to search results"), systemImage: "chevron.left")
                }.buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: preview.title).desktopUIFont(.headline)
                        Text(verbatim: preview.source.lookupLabel(in: workspace.state))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        WorkspaceLookupPreview(workspace: workspace, source: preview.source, chat: draft) {
                            WorkspaceLookupActions(workspace: workspace, source: preview.source, draft: draft,
                                                   composing: composing, options: options, current: current,
                                                   close: close, openChat: openChat)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }
            } else {
                controls
                Divider()
                results
                    .task { await Task.yield(); if !Task.isCancelled { focused = true } }
            }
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
            let input = WorkspaceSearchRequest(workspace: id, draft: OptionsRequest(draft), query: query.trimmed,
                                               area: area, kind: kind, cursor: cursors.last)
            let response: WorkspaceSearchPage? = try? await workspace.authenticated().post(["context", "search"], body: input)
            guard !Task.isCancelled, current(), token == request,
                  input.query == query.trimmed, input.area == area, input.kind == kind else { return }
            request = nil
            guard let response, response.hits.allSatisfy({ hit in
                hit.source.workspace == id && WorkspaceLookup.wellFormed(hit.source) &&
                    WorkspaceLookup.owns(hit.source, in: workspace.state) &&
                    (input.area == nil || input.area == hit.source.area) &&
                    (input.kind == nil || input.kind == hit.source.kind)
            }) else { failed = true; return }
            page = response
            selected = response.hits.first?.source
        }
    }

    private var controls: some View {
        VStack(spacing: 6) {
            HStack {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary())
                    TextField(L10n.text("Search workspace"), text: $query)
                        .focused($focused)
                        .accessibilityIdentifier("workspace-search-input")
                        .onSubmit {
                            if let selected, let hit = hits.first(where: { $0.source == selected }) {
                                preview = hit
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
                }.desktopInput(.search)
                if request == nil {
                    Button(L10n.text("Search")) { search() }.disabled(!canSearch)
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
            }
        }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if let page {
                        ForEach(page.hits) { hit in
                            Button {
                                selected = hit.source
                                preview = hit
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: hit.source.lookupLabel(in: workspace.state))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                    Text(verbatim: hit.title).desktopUIFont(.body, weight: .medium).lineLimit(2)
                                    Text(verbatim: hit.excerpt).desktopUIFont(.callout).lineLimit(2)
                                }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(hit.source == selected ? palette.selection.background : .clear,
                                                in: .rect(cornerRadius: 8))
                                    .contentShape(.rect)
                            }.buttonStyle(.plain).id(hit.source)
                        }
                        if page.hits.isEmpty {
                            Text(L10n.text(page.issues.isEmpty ? "No matching sources." : "No matches in the available sources."))
                        }
                        ForEach(Array(page.issues.enumerated()), id: \.offset) { _, issue in
                            let owner = workspace.state.areas.first { $0.id == issue.area }?.name
                            let parts = [owner, issue.kind.lookupTitle, issue.explanation].compactMap { $0 }
                            Text(verbatim: parts.joined(separator: " · ")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        HStack {
                            if !cursors.isEmpty {
                                Button(L10n.text("Previous page")) { search(Array(cursors.dropLast())) }
                            }
                            Spacer()
                            if let next = page.nextCursor {
                                Button(L10n.text("Next page")) { search(cursors + [next]) }
                            }
                        }
                    } else if request != nil {
                        ProgressView().controlSize(.small)
                    } else if failed {
                        Text(L10n.text("Search failed. Check access and search again without sensitive information."))
                        Button(L10n.text("Retry")) { search() }
                    } else if query.trimmed.utf8.count > 512 {
                        Text(L10n.text("Shorten your search to 512 bytes or fewer."))
                    } else {
                        Text(L10n.text("Press Return to search. Connected services may receive the search terms."))
                            .foregroundStyle(DesktopSecondary())
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: selected, initial: true) {
                if let selected { proxy.scrollTo(selected) }
            }
        }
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
        failed = false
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

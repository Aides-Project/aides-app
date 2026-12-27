import AidesCore
import SwiftUI

struct ComponentNotesPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    var copy: (SelectionHandoff, SelectionExcerpt)? = nil
    @ViewState private var session: ComponentNoteSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    private var target: UUID? {
        guard let source = client.noteSource(for: binding)?["apple"] else { return nil }
        return UUID(uuidString: source.text("device"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if copy == nil {
                HStack {
                    Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { reload = UUID() } label: {
                        Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                    }.labelStyle(.iconOnly).help(L10n.text("Reload")).buttonStyle(DesktopIconButtonStyle())
                        .disabled(!connected || (session?.current == true &&
                            (session?.locked == true || session?.editing != nil || session?.comparison != nil)))
                }
            }
            if !connected {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let target, !workspace.state.devices.contains(where: { $0.id == target }) {
                Text(L10n.text("Device no longer paired")).foregroundStyle(DesktopWarning())
            } else if let session, session.current {
                if copy == nil, let label = AppleBindingSummary.label(session.source, page: binding,
                    deviceName: { workspace.deviceLabel($0) }) {
                    Text(verbatim: label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                ComponentNoteForm(workspace: workspace, session: session)
                    .preference(key: SettingsDraftKey.self, value: (session.dirty || session.comparison != nil) && !session.verified)
                    .preference(key: SettingsBusyKey.self, value: session.waiting != nil || (session.editing != nil && session.busy))
            } else if failed || session != nil {
                Text(ccText("Couldn’t verify Notes access. Check the device and Notes permissions, then reload.",
                            "无法核实备忘录访问权限。请检查目标设备和备忘录权限，再重新载入。"))
                    .foregroundStyle(DesktopWarning())
                if copy != nil {
                    Button(L10n.text("Reload")) { reload = UUID() }.buttonStyle(.desktopFlat)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .task(id: connected ? reload : nil) {
            clear()
            guard connected else { return }
            guard let target, workspace.state.devices.contains(where: { $0.id == target }) else {
                failed = true
                return
            }
            let epoch = client.epoch, reset = workspace.workspaceResetRevision, device = workspace.deviceID
            do {
                let page = try await client.notePage(binding)
                try Task.checkCancellation()
                guard epoch == client.epoch, self.target == target else { throw CancellationError() }
                session = try ComponentNoteSession(client: client, binding: binding, page: page, copy: copy) { [workspace] in
                    workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
                    workspace.workspaceResetRevision == reset && workspace.deviceID == device &&
                    workspace.state.devices.contains { $0.id == target }
                }
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: workspace.workspaceResetRevision) { clear(); reload = UUID() }
        .onChange(of: workspace.deviceID) { clear(); reload = UUID() }
        .onChange(of: session?.current) { if session?.current == false { session?.close() } }
        .onDisappear { clear() }
    }

    private func clear() {
        session?.close()
        session = nil
        failed = false
    }
}

struct ComponentNoteForm: View {
    let workspace: Workspace
    let session: ComponentNoteSession
    @FocusState private var focused: Bool
    @ViewState private var confirmDiscard = false
    @Environment(\.desktopTypography) private var typography

    private func label(_ key: String) -> String { session.label(key) }
    private var query: Binding<String> { Binding(get: { session.query }, set: { session.changeQuery($0) }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let message = session.message { Text(verbatim: message).foregroundStyle(DesktopWarning()) }
            if session.verified { Label(label("verified"), systemImage: "checkmark.circle") }
            if session.busy { ProgressView().controlSize(.small) }
            if session.handoff != nil {
                if session.editing == .create {
                    Text(L10n.text("Only the selected text will be saved as a new note."))
                    Text(verbatim: session.draft).desktopContentFont().fixedSize(horizontal: false, vertical: true)
                    Text(L10n.text("Changes to Apple Notes may sync to other devices.")).foregroundStyle(DesktopSecondary())
                    Button(L10n.text("Review new note")) { session.save() }
                        .buttonStyle(.desktopFlatProminent).disabled(session.change == nil)
                }
            } else {
                Text(label("notice")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let editing = session.editing {
                    editor(editing)
                } else if let row = session.selected {
                    details(row)
                } else {
                    browser
                }
            }
        }
        .disabled(session.locked)
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.layoutDirection, session.page.copy.direction)
        .environment(\.locale, L10n.locale)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("component-apple-notes")
        .confirmationDialog(L10n.text("Discard your edits to this note?"), isPresented: $confirmDiscard,
                            titleVisibility: .visible) {
            Button(label("discard"), role: .destructive) {
                guard !session.locked else { return }
                session.discard()
            }
            Button(L10n.text("Keep editing"), role: .cancel) {}
        } message: {
            if session.editing == .create {
                Text(ccText("The unsaved note on this page will be discarded.", "将丢弃此页尚未保存的新备忘录。"))
            } else {
                Text(L10n.text("Only unsaved changes will be lost. The original note will not be deleted."))
            }
        }
        .sheet(isPresented: Binding(get: { session.waiting != nil }, set: { shown in
            if !shown, let pending = session.waiting { session.decide(pending, allow: false) }
        })) {
            if let pending = session.waiting {
                ComponentApprovalSheet(source: session.client.pagePresentation(session.binding).label,
                    summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { choice in
                        session.decide(pending, allow: choice == true)
                    }.interactiveDismissDisabled().task { await session.pickup(pending) }
            }
        }
    }

    private func actions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { content() }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) { content() }
        }
    }

    @ViewBuilder private var browser: some View {
        if session.permits(.search) {
            HStack {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    TextField(label("query"), text: query).focused($focused).accessibilityLabel(label("query"))
                        .onSubmit { session.browse(.search) }
                    DesktopClearSearch(text: query) { focused = true }
                }.desktopInput(.search)
                Button(label("search")) { session.browse(.search) }.disabled(!session.canSearch)
            }
            if !session.query.trimmed.isEmpty && !session.canSearch {
                Text(ccText("Use a search term of up to 256 UTF-8 bytes.", "搜索词最长为 256 个 UTF-8 字节。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            }
        }
        actions {
            if session.permits(.list) {
                Button { session.browse(.list) } label: { Label(label("list"), systemImage: "folder") }
            }
            if session.permits(.create) {
                Button { session.edit(.create) } label: { Label(label("new"), systemImage: "square.and.pencil") }
                    .buttonStyle(.desktopFlatProminent)
            }
        }
        if let listing = session.listing {
            if session.rows.isEmpty {
                if listing == .search {
                    Text(ccText("No notes match this search.", "没有符合搜索条件的备忘录。")).foregroundStyle(DesktopSecondary())
                    Button(ccText("Clear search", "清除搜索")) { session.changeQuery(""); focused = true }
                } else { Text(label("empty")).foregroundStyle(DesktopSecondary()) }
            }
            ForEach(Array(session.rows.enumerated()), id: \.element.id) { index, row in
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    identity(row, position: session.offset + index + 1)
                    actions {
                        if session.permits(.get) { Button(label("get")) { session.read(row) } }
                        if session.permits(.open) { Button(label("open")) { session.open(row) } }
                    }
                }.accessibilityElement(children: .contain)
            }
            if session.offset > 0 || session.next != nil {
                actions {
                    Button(label("previous")) { session.browse(listing, start: max(0, session.offset - 10)) }
                        .disabled(session.offset == 0)
                    Button(label("next")) { if let next = session.next { session.browse(listing, start: next) } }
                        .disabled(session.next == nil)
                }
            }
        }
    }

    private func identity(_ row: ComponentNoteSummary, position: Int? = nil, text: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if text != row.title && text?.hasPrefix(row.title + "\n") != true {
                HStack(alignment: .firstTextBaseline) {
                    if let position { Text(verbatim: "#\(position)").desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                    Text(verbatim: row.title).desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
                }
            }
            ServiceFacts([label("modified"), row.modified.formatted(
                .dateTime.year().month().day().hour().minute().second().locale(L10n.locale))])
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func details(_ row: ComponentNoteSummary) -> some View {
        actions {
            if session.comparison == nil {
                Button { session.back() } label: { Label(label("back"), systemImage: "chevron.backward") }
            }
            Button(session.comparison == nil ? label("refresh") : label("compare")) { session.read(row) }
            if session.permits(.open), session.comparison == nil { Button(label("open")) { session.open(row) } }
        }
        if let comparison = session.comparison {
            Text(label("draft")).desktopUIFont(.headline)
            Text(verbatim: comparison).desktopContentFont().textSelection(.enabled)
            Button(label("discard")) { confirmDiscard = true }
            Divider()
            if session.note != nil { Text(label("current")).desktopUIFont(.headline) }
        }
        if let note = session.note {
            identity(note.summary, text: note.text)
            if note.truncated { Text(label("truncated")).foregroundStyle(DesktopSecondary()) }
            if !note.writable { Label(label("readonly"), systemImage: "lock").foregroundStyle(DesktopSecondary()) }
            if note.writable, session.comparison == nil {
                actions {
                    if session.permits(.update) { Button(label("edit")) { session.edit(.update) } }
                    if session.permits(.append) { Button(label("append")) { session.edit(.append) } }
                }
            }
            SelectionText(note.text, style: .content)
                .environment(\.selectionSource, session.binding)
                .id(note.revision)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func editor(_ action: ComponentNoteAction) -> some View {
        if let note = session.note { identity(note.summary) }
        let heading = label(action == .append ? "extra" : "text")
        Text(heading).desktopUIFont(.headline)
        if action != .append { Text(label("hint")).foregroundStyle(DesktopSecondary()) }
        TextEditor(text: Binding(get: { session.draft }, set: { session.type($0) }))
            .desktopContentFont().scrollContentBackground(.hidden).frame(height: max(160, typography.contentSize * 10))
            .desktopInput(.multiline).accessibilityLabel(heading)
        if session.change == nil && session.dirty {
            Text(label("limit")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
        actions {
            Button(label("cancel")) {
                if session.dirty { confirmDiscard = true } else { session.discard() }
            }.keyboardShortcut(.cancelAction)
            Button(label(action.rawValue)) { session.save() }
                .buttonStyle(.desktopFlatProminent).disabled(session.change == nil)
        }
    }
}

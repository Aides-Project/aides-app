import AidesCore
import SwiftUI

struct ComponentMusicPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    @ViewState private var session: ComponentMusicSession?
    @ViewState private var failure: String?
    @ViewState private var reload = UUID()

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
                Button { reload = UUID() } label: {
                    Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload")).buttonStyle(DesktopIconButtonStyle())
                    .disabled(!connected || session?.busy == true || session?.waiting != nil)
            }
            if !connected {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let session, session.current {
                ComponentMusicForm(workspace: workspace, session: session)
            } else if failure != nil || session != nil {
                Text(failure ?? L10n.text("Review required")).foregroundStyle(DesktopWarning())
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .task(id: connected ? reload : nil) {
            clear()
            guard connected else { return }
            let epoch = client.epoch, reset = workspace.workspaceResetRevision, device = workspace.deviceID
            do {
                let response = try await client.pageRequest("page", binding: binding)
                let package = client.installations.first { $0["id"] == binding["installation"] }
                let page = try ComponentPage(response["page"] ?? .null,
                    tables: package?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
                try Task.checkCancellation()
                guard epoch == client.epoch, page.localized, page.copy.tables["en"]?["ui.music.selectSong"] != nil,
                      let id = client.musicSource(for: binding)?["apple"]?.text("device"),
                      let target = UUID(uuidString: id)
                else { throw ComponentPage.Invalid.unsupported }
                session = try ComponentMusicSession(client: client, binding: binding, page: page) { [workspace] in
                    workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
                    workspace.workspaceResetRevision == reset && workspace.deviceID == device &&
                    workspace.state.devices.contains { $0.id == target }
                }
            } catch { if !Task.isCancelled { failure = AppleBindingSummary.loadFailure(error) } }
        }
        .onChange(of: workspace.workspaceResetRevision) { clear(); reload = UUID() }
        .onChange(of: workspace.deviceID) { clear(); reload = UUID() }
        .onChange(of: session?.current) { if session?.current == false { session?.close() } }
        .onDisappear { clear() }
    }

    private func clear() {
        session?.close()
        session = nil
        failure = nil
    }
}

struct ComponentMusicForm: View {
    typealias Item = ComponentMusicItem
    let workspace: Workspace
    let session: ComponentMusicSession
    @FocusState private var focused: Bool
    @ViewState private var narrow = false
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette

    // Artists, playlist visibility and destinations are part of the review.
    // Keep them readable even on the light paper background.
    private var metadataInk: Color {
        palette.readable(palette.surface, on: palette.surface, target: palette.increased ? 8 : 6.5, minimumMix: 0).color
    }

    private var columns: AnyLayout {
        narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
            AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    }
    private func label(_ key: String) -> String { session.label(key) }
    private var query: Binding<String> { Binding(get: { session.query }, set: { session.changeQuery($0) }) }
    private var canBrowse: Bool { session.permits(.list) || session.permits(.search) }

    private var source: String {
        let grant = session.source["apple"]
        let target = UUID(uuidString: grant?.text("device") ?? "")
        var parts = [AppleSourceCopy.title("apple.music"), workspace.deviceLabel(target)]
        if let name = grant?.text("label"), name != parts.first { parts.append(name) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var body: some View {
        let breakpoint = max(520, typography.uiSize * 39)
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(metadataInk)
            if canBrowse && !session.canChoose && !session.permits(.createplaylist) {
                Label(label("readOnly"), systemImage: "lock").desktopUIFont(.callout)
            }
            if let message = session.message {
                Text(verbatim: message).foregroundStyle(DesktopWarning())
            }
            if session.opened { Label(label("opened"), systemImage: "checkmark.circle") }
            if let saved = session.saved {
                Label(label("verified"), systemImage: "checkmark.circle")
                item(saved, saved: true)
            }
            if session.busy { ProgressView().controlSize(.small) }
            if session.canChoose && (session.song != nil || session.playlist != nil) { selections }
            if session.permits(.createplaylist) { creation }
            if canBrowse { browse }
            if let result = session.result { results(result) }
            else if canBrowse && session.saved == nil && session.message == nil && !session.busy {
                Text(label("empty")).foregroundStyle(metadataInk)
            }
        }
        .disabled(session.locked)
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .onGeometryChange(for: Bool.self) { $0.size.width < breakpoint } action: { narrow = $0 }
        .environment(\.layoutDirection, session.page.copy.direction)
        .environment(\.locale, Locale(identifier: session.page.copy.languages.first ?? "en"))
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("component-music")
        .preference(key: SettingsDraftKey.self, value: !session.name.isEmpty)
        .preference(key: SettingsBusyKey.self, value: session.waiting != nil || session.busy)
        .sheet(isPresented: Binding(get: { session.waiting != nil }, set: { shown in
            if !shown, let pending = session.waiting { session.decide(pending, allow: false) }
        })) {
            if let pending = session.waiting {
                ComponentApprovalSheet(source: source, summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { decision in
                        session.decide(pending, allow: decision == true)
                    }.interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }

    private var browse: some View {
        VStack(alignment: .leading, spacing: 10) {
            columns {
                DesktopPicker(label("kind"), selection: Binding(get: { session.kind }, set: { session.category($0) }),
                              options: [LibraryMusicKind.song, .album, .artist, .playlist].map {
                                  DesktopOption($0, label($0.rawValue))
                              })
                if session.permits(.list) {
                    Button(label("list")) { session.browse(.list) }.buttonStyle(.desktopFlatProminent)
                }
            }
            if session.permits(.search) {
                HStack {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                        TextField(label("query"), text: query)
                            .focused($focused).onSubmit { session.browse(.search) }
                            .accessibilityLabel(label("query"))
                        DesktopClearSearch(text: query) { focused = true }
                    }.desktopInput(.search)
                    Button(label("search")) { session.browse(.search) }.disabled(!session.canSearch)
                }
            }
        }
    }

    private var creation: some View {
        DisclosureGroup(label("createplaylist")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(label("createHint")).desktopUIFont(.callout).foregroundStyle(metadataInk)
                columns {
                    TextField(label("name"), text: Binding(get: { session.name }, set: { session.changeName($0) }))
                        .desktopInput().accessibilityLabel(label("name"))
                    Button(label("createplaylist")) { session.create() }
                        .buttonStyle(.desktopFlatProminent).disabled(!session.canCreate)
                }
            }.padding(.vertical, 6)
        }
    }

    private var selections: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let song = session.song { metadata(song, heading: label("selectedSong")) }
            if let playlist = session.playlist { metadata(playlist, heading: label("selectedPlaylist")) }
            if session.song != nil && session.playlist != nil {
                Text(label("appendHint")).desktopUIFont(.callout).foregroundStyle(metadataInk)
            }
            columns {
                if session.song != nil && session.playlist != nil {
                    Button(label("append")) { session.append() }
                        .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("music-append")
                }
                Button(label("clear")) { session.clearSelection() }
            }
            Divider()
        }
    }

    private func metadata(_ row: Item, heading: String? = nil, readOnly: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let heading { Text(verbatim: heading).desktopUIFont(.callout).foregroundStyle(metadataInk) }
            Text(verbatim: row.name).desktopUIFont(.headline)
            let details = [row.artist, row.album].filter { !$0.isEmpty }
            if !details.isEmpty { Text(verbatim: details.joined(separator: "\n")).foregroundStyle(metadataInk) }
            if row.kind == .playlist {
                HStack {
                    if row.isPublic { Text(label("isPublic")) }
                    else if row.editable { Text(label("isPrivate")) }
                    if !row.editable || readOnly || !session.canChoose { Text(label("readOnly")) }
                }.desktopUIFont(.callout).foregroundStyle(metadataInk)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func item(_ row: Item, index: Int? = nil, detail: Bool = false, saved: Bool = false) -> some View {
        let title = (index.map { "#\($0) " } ?? "") + label(row.kind.rawValue)
        let selected = row == session.song || row == session.playlist
        let writable = detail && session.result?.writable == true
        return columns {
            metadata(row, heading: title, readOnly: detail && !writable)
            ViewThatFits(in: .horizontal) {
                HStack { actions(row, detail: detail, saved: saved, writable: writable, selected: selected) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) {
                    actions(row, detail: detail, saved: saved, writable: writable, selected: selected)
                }
            }
            .layoutPriority(1)
            .accessibilityHint(Text(verbatim: [row.name, row.artist, row.album].filter { !$0.isEmpty }.joined(separator: ", ")))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title + ", " + row.name))
    }

    @ViewBuilder private func actions(_ row: Item, detail: Bool, saved: Bool, writable: Bool, selected: Bool) -> some View {
        if session.permits(.get) {
            Button(label(detail || saved ? "refresh" : "get")) { session.details(row) }
        }
        if session.canChoose && (row.kind == .song || writable) {
            Button { session.choose(row) } label: {
                if selected {
                    Label(label(row.kind == .song ? "selectedSong" : "selectedPlaylist"), systemImage: "checkmark")
                } else {
                    Text(label(row.kind == .song ? "selectSong" : "selectPlaylist"))
                }
            }.accessibilityAddTraits(selected ? .isSelected : [])
        }
        if row.kind != .video && session.permits(.open) {
            Button(label("open")) { session.locate(row) }
        }
    }

    @ViewBuilder private func results(_ result: ComponentMusicPage) -> some View {
        if session.canGoBack {
            Button { session.back() } label: { Label(label("back"), systemImage: "chevron.backward") }
        }
        if let parent = result.item { item(parent, detail: true) }
        if !session.busy && session.message == nil && result.rows.isEmpty && (result.item == nil || result.item?.kind.children != nil) {
            Text(label("noItems")).foregroundStyle(metadataInk)
        }
        ForEach(Array(result.rows.enumerated()), id: \.element.id) { index, row in
            Divider()
            item(row, index: result.offset + index + 1)
        }
        if result.offset > 0 || result.next != nil {
            HStack {
                Button(label("previous")) { session.move(forward: false) }.disabled(result.offset == 0)
                Button(label("next")) { session.move(forward: true) }.disabled(result.next == nil)
            }
        }
    }
}

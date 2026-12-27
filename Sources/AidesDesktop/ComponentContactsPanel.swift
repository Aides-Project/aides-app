import AidesCore
import AppKit
import SwiftUI

struct ComponentContactsPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    @ViewState private var session: ComponentContactSession?
    @ViewState private var failure: String?
    @ViewState private var reload = UUID()

    private var connected: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition
    }

    private var target: UUID? {
        guard let source = client.contactSource(for: binding)?["apple"] else { return nil }
        return UUID(uuidString: source.text("device"))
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
            }.buttonStyle(.plain)
            if !connected {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if let target, !workspace.state.devices.contains(where: { $0.id == target }) {
                Text(L10n.text("Device no longer paired")).foregroundStyle(DesktopWarning())
            } else if let session, session.current {
                let source = AppleBindingSummary.label(session.source, page: binding) { id in
                    workspace.state.devices.contains(where: { $0.id == id }) ? workspace.deviceLabel(id) : nil
                }
                if let source { Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                ComponentContactsForm(workspace: workspace, session: session)
            } else if failure != nil || session != nil {
                Text(failure ?? L10n.text("Review required")).foregroundStyle(DesktopWarning())
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: connected ? reload : nil) {
            clear()
            guard connected else { return }
            guard let target, workspace.state.devices.contains(where: { $0.id == target }) else {
                failure = L10n.text("Review required")
                return
            }
            let epoch = client.epoch, reset = workspace.workspaceResetRevision, device = workspace.deviceID
            do {
                let response = try await client.pageRequest("page", binding: binding)
                let item = client.installations.first { $0["id"] == binding["installation"] }
                let page = try ComponentPage(response["page"] ?? .null,
                    tables: item?["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
                try Task.checkCancellation()
                guard page.localized, epoch == client.epoch, self.target == target,
                      page.copy.tables["en"]?["ui.contacts.select"] != nil else { throw ComponentPage.Invalid.unsupported }
                session = try ComponentContactSession(client: client, binding: binding, page: page) { [workspace] in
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

struct ComponentContactsForm: View {
    let workspace: Workspace
    let session: ComponentContactSession
    @FocusState private var focused: Bool
    @ViewState private var narrow = false
    @Environment(\.desktopTypography) private var typography

    private func label(_ key: String) -> String { session.label(key) }
    private func text(_ key: String) -> Binding<String> {
        Binding(get: { key == "query" ? session.query : session.draft[key] ?? "" },
                set: { session.type(key, $0) })
    }

    private var hasEdits: Bool {
        guard !session.verified else { return false }
        return session.draft.contains { key, value in
            switch session.editing {
            case .rename: return value != (session.contact?.text(key) ?? "")
            case .replace: return value != (session.selected?.text("value") ?? "")
            default: return !value.isEmpty
            }
        }
    }

    private var columns: AnyLayout {
        narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
            AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    }

    var body: some View {
        let breakpoint = max(470, typography.uiSize * 35)
        VStack(alignment: .leading, spacing: 14) {
            if let message = session.message {
                Text(verbatim: message).foregroundStyle(DesktopWarning())
            }
            if session.verified {
                Label(label("verified"), systemImage: "checkmark.circle")
            }
            if session.busy { ProgressView().controlSize(.small) }
            if let contact = session.contact {
                details(contact)
            } else {
                if session.permits(.search) && session.permits(.duplicates) {
                    Picker(session.page.title, selection: Binding(get: { session.creating },
                        set: { session.reset(creating: $0) })) {
                        Text(label("search")).tag(false)
                        Text(label("newContact")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 350, alignment: .leading)
                        .accessibilityLabel(session.page.title)
                }
                if session.creating { creation } else { search }
                if session.result != nil {
                    matches
                    pagination
                    if let action = session.creation, session.permits(action) {
                        Button(label(action.rawValue)) { session.create(action) }
                            .buttonStyle(.desktopFlatProminent)
                    }
                }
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
        .accessibilityIdentifier("component-contacts")
        .preference(key: SettingsDraftKey.self, value: hasEdits)
        .preference(key: SettingsBusyKey.self, value: session.waiting != nil || (hasEdits && session.busy))
        .sheet(isPresented: Binding(get: { session.waiting != nil }, set: { shown in
            if !shown, let pending = session.waiting { session.decide(pending, allow: false) }
        })) {
            if let pending = session.waiting {
                ComponentApprovalSheet(source: session.client.pagePresentation(session.binding).label,
                    summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices(pending).labels(in: workspace, reviewing: true)) { choice in
                        session.decide(pending, allow: choice == true)
                    }.interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }

    private var search: some View {
        HStack {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(label("query"), text: text("query"))
                    .focused($focused).onSubmit { session.readPage() }
                    .accessibilityLabel(label("query"))
                DesktopClearSearch(text: text("query")) { focused = true }
            }.desktopInput(.search)
            Button(label("search")) { session.readPage() }
                .buttonStyle(.desktopFlatProminent)
                .disabled(session.query.trimmed.isEmpty || session.query.utf8.count > 128)
        }
    }

    private func input(_ key: String, storage: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label(key)).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            TextField("", text: text(storage ?? key)).desktopInput().accessibilityLabel(label(key))
        }
    }

    private var names: some View {
        Group {
            columns { input("givenName"); input("familyName") }
            input("organization")
        }
    }

    @ViewBuilder private var creation: some View {
        if let hint = session.page.copy.message("contacts.createHint") {
            Text(verbatim: hint).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        names
        columns { input("email"); input("phone") }
        Button(label("duplicates")) { session.readPage() }.disabled(!session.validDraft)
    }

    private func identity(_ row: ComponentJSON, position: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                if let position { Text(verbatim: "#\(position)").desktopUIFont(.callout).foregroundStyle(DesktopSecondary()) }
                Text(verbatim: row.text("name")).desktopUIFont(.headline)
            }
            if !row.text("organization").isEmpty, row["name"] != row["organization"] {
                Text(verbatim: row.text("organization")).foregroundStyle(DesktopSecondary())
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var matches: some View {
        if !session.rows.isEmpty || (!session.busy && session.message == nil) {
            Text(label(session.rows.isEmpty ? "noMatches" : "matches")).desktopUIFont(.headline)
        }
        ForEach(Array(session.rows.enumerated()), id: \.element.fieldID) { index, row in
            Divider()
            HStack {
                identity(row, position: session.offset + index + 1)
                if session.permits(.get) {
                    Button(label("select")) { session.choose(row) }
                }
            }.accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private var pagination: some View {
        if session.offset > 0 || session.next != nil {
            HStack {
                Button(label("previous")) { session.readPage(max(0, session.offset - 20)) }
                    .disabled(session.offset == 0)
                Button(label("next")) { if let next = session.next { session.readPage(next) } }
                    .disabled(session.next == nil)
            }
        }
    }

    @ViewBuilder private func details(_ row: ComponentJSON) -> some View {
        Button { session.back() } label: {
            Label(label("back"), systemImage: "chevron.backward")
        }
        identity(row, position: session.position)
        if let editing = session.editing {
            editor(editing)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack { selectors }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { selectors }
            }
            if let field = session.field, session.result != nil {
                Divider()
                Text(label(field.rawValue)).desktopUIFont(.headline)
                if field == .name {
                    ForEach(ComponentContactAction.names, id: \.self) { key in
                        LabeledContent(label(key), value: row.text(key))
                    }
                    if session.permits(.rename) { Button(label("rename")) { session.edit(.rename) } }
                } else {
                    values
                    pagination
                    columns {
                        if session.permits(.append) { Button(label("append")) { session.edit(.append) } }
                        if session.permits(.replace), session.selected != nil {
                            Button(label("replace")) { session.edit(.replace) }
                        }
                    }
                    if let selection = session.address {
                        ContactAddressHandoff(workspace: workspace, client: session.client,
                                              binding: session.binding, selection: selection)
                    }
                }
            }
        }
    }

    @ViewBuilder private var selectors: some View {
        ForEach([ContactField.name, .phone, .email], id: \.rawValue) { field in
            Button(label(field.rawValue)) { session.read(field) }
                .accessibilityAddTraits(session.field == field ? .isSelected : [])
        }
        if let field = session.field {
            Button { session.read(field) } label: {
                Label(label("refresh"), systemImage: "arrow.clockwise")
            }.labelStyle(.iconOnly).help(label("refresh"))
        }
    }

    @ViewBuilder private var values: some View {
        if !session.busy && session.message == nil && session.rows.isEmpty { Text(label("noValues")).foregroundStyle(DesktopSecondary()) }
        ForEach(session.rows, id: \.fieldID) { entry in
            let selected = session.selected == entry
            Button { session.choose(entry) } label: {
                HStack {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        if !entry.text("label").isEmpty {
                            Text(verbatim: entry.text("label")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        }
                        Text(verbatim: entry.text("value")).fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected {
                Button {
                    guard session.current, session.selected == entry else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.text("value"), forType: .string)
                } label: {
                    Label(L10n.text("Copy"), systemImage: "doc.on.doc")
                }.labelStyle(.iconOnly).help(L10n.text("Copy"))
            }
        }
    }

    @ViewBuilder private func editor(_ mode: ComponentContactAction) -> some View {
        Text(label(mode.rawValue)).desktopUIFont(.headline)
        if mode == .rename { names } else {
            if let entry = session.selected { Text(verbatim: entry.text("value")) }
            input("newValue", storage: "value")
        }
        columns {
            Button(label("cancel")) { session.edit(nil) }.keyboardShortcut(.cancelAction)
            Button(label("review")) { session.save() }.buttonStyle(.desktopFlatProminent)
                .disabled(session.update == nil)
        }
    }
}

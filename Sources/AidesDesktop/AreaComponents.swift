import AidesCore
import SwiftUI

struct AreaComponentsSection: View {
    let workspace: Workspace
    let area: Area
    let browse: () -> Void
    @ViewState private var client: ComponentClient
    @ViewState private var showing = false
    @ViewState private var wantsCatalog = false
    @ViewState private var failure: String?
    @FocusState private var focused: Bool

    init(workspace: Workspace, area: Area, client: ComponentClient? = nil, browse: @escaping () -> Void) {
        self.workspace = workspace
        self.area = area
        self.browse = browse
        let management = client ?? ComponentClient(workspace: workspace, area: area.id)
        management.includeLegacyIcons = true
        _client = ViewState(initialValue: management)
    }

    var body: some View {
        Section {
            Button { showing = true } label: {
                HStack {
                    Text(L10n.text("Manage components"))
                    Spacer()
                    Text(verbatim: client.revision == nil ? "—" : String(client.members.count))
                        .foregroundStyle(.secondary).monospacedDigit()
                    Image(systemName: "chevron.right").desktopUIFont(.callout).foregroundStyle(.secondary)
                }.frame(minHeight: 30).contentShape(.rect)
            }
            .buttonStyle(.plain).focused($focused)
            .disabled(!client.supportsMembership || client.busy)
            .accessibilityIdentifier("area-component-management")
            AreaComponentSwitch(enabled: Binding(get: { client.areaEnabled }, set: { enabled in
                guard !client.busy, let revision = client.revision else { return }
                failure = nil
                Task {
                    do { try await client.setAreaEnabled(enabled, at: revision) }
                    catch { failure = L10n.error(error.localizedDescription) }
                }
            }), available: client.supportsMembership, failure: failure ?? client.message ?? (client.revision != nil && !client.supportsMembership ?
                L10n.text("Update the App Server to manage Area components.") : nil)) {
                failure = nil
                Task { await client.refresh(force: true) }
            }
            .disabled(client.busy)
        } header: {
            DesktopSectionHeader(L10n.text("Components"))
        }
        .sheet(isPresented: $showing, onDismiss: {
            focused = true
            if wantsCatalog { wantsCatalog = false; browse() }
        }) {
            AreaComponentsManager(client: client, area: area) {
                wantsCatalog = true
                showing = false
            }
            .componentArtwork(client: client, workspace: workspace)
        }
        .task(id: workspace.state.revision) {
            guard !client.busy, workspace.isConnected, workspace.connectionError == nil else { return }
            await client.refresh()
        }
        .onChange(of: workspace.isConnected && workspace.connectionError == nil, initial: true) { _, connected in
            if !connected {
                client.invalidate()
                failure = L10n.text("Reconnect in Settings → Server to manage components.")
                showing = false
            } else if failure != nil {
                failure = nil
                Task { await client.refresh(force: true) }
            }
        }
        .onDisappear { client.invalidate() }
    }
}

struct AreaComponentSwitch: View {
    @Binding var enabled: Bool
    var available = true
    let failure: String?
    let reload: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("Enable components in this Area"))
                Text(L10n.text("Turning this off pauses components and related automations in this Area. Settings and data are kept."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let failure {
                    Text(failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    Button(L10n.text("Reload"), action: reload)
                }
            }
            Spacer(minLength: 0)
            Toggle(L10n.text("Enable components in this Area"), isOn: $enabled)
                .labelsHidden().toggleStyle(.switch).fixedSize().disabled(!available)
                .accessibilityIdentifier("area-components-enabled")
        }.padding(.vertical, 3)
    }
}

struct AreaComponentLayout {
    let stacked: Bool
    let sidebar: CGFloat
    let columns: Int

    init(width: CGFloat, font: CGFloat) {
        sidebar = min(224, 204 + max(0, font - 13) * 4)
        stacked = width < sidebar + 370 + max(0, font - 13) * 10
        let available = width - (stacked ? 40 : sidebar + 41)
        columns = available >= 572 + max(0, font - 13) * 28 ? 2 : 1
    }
}

struct AreaComponentsManager: View {
    let client: ComponentClient
    let area: Area
    let browse: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @ViewState private var failure: String?
    @ViewState private var removing: ComponentJSON?
    @ViewState private var removalRevision: Int?
    @ViewState private var pending: String?
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(L10n.text("Manage components")).desktopUIFont(.title2, weight: .semibold)
                Text(verbatim: area.name).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            Divider()
            if let error = failure ?? client.message {
                HStack {
                    Text(error).foregroundStyle(DesktopWarning())
                    Spacer()
                    Button(L10n.text("Reload")) {
                        failure = nil
                        Task { await client.refresh(force: true) }
                    }
                }.padding(14)
            }
            if client.revision == nil {
                if client.message == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { Spacer() }
            } else {
                GeometryReader { box in
                    let layout = AreaComponentLayout(width: box.size.width, font: typography.uiSize)
                    if layout.stacked {
                        VStack(spacing: 0) {
                            joined.frame(height: min(185, box.size.height * 0.4))
                            Divider()
                            available(layout)
                        }
                    } else {
                        HStack(spacing: 0) {
                            joined.frame(width: layout.sidebar)
                            Divider()
                            available(layout)
                        }
                    }
                }
            }
            Divider()
            Text(client.areaEnabled ?
                 L10n.text("Adding grants no access. Use Configure components in Area Settings to choose permissions.") :
                 L10n.text("Components are paused in this Area."))
                .desktopUIFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(minWidth: 350, idealWidth: 920, maxWidth: .infinity, minHeight: 400, idealHeight: 600, maxHeight: .infinity)
        .interactiveDismissDisabled(pending != nil)
        .alert(L10n.text("Remove from Area?"), isPresented: Binding(get: { removing != nil },
            set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button(L10n.text("Remove"), role: .destructive) {
                if let revision = removalRevision { change(item, joined: false, at: revision) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { item in
            Text(item.componentName + " · " + area.name + "\n" +
                 L10n.text("Bindings, dependent permissions and automations in this Area will be removed. The installation, data and other Areas are kept."))
        }
    }

    private var joined: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Added to this Area")).desktopUIFont(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if client.members.isEmpty {
                        Text(L10n.text("Choose from Workspace components.")).foregroundStyle(.secondary)
                    }
                    ForEach(client.members, id: \.fieldID) { item in
                        card(item, kind: .remove)
                    }
                }.padding(3)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(14)
    }

    private func available(_ layout: AreaComponentLayout) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Workspace components")).desktopUIFont(.headline)
            if client.installations.isEmpty {
                ContentUnavailableView {
                    Label(L10n.text("No components added"), systemImage: "square.stack.3d.up")
                } actions: {
                    Button(L10n.text("Browse official catalog"), action: browse).buttonStyle(.desktopFlatProminent)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12),
                                             count: layout.columns), spacing: 12) {
                        ForEach(client.installations, id: \.fieldID) { item in
                            card(item, kind: client.isMember(item) ? .added : .add)
                        }
                    }.padding(3)
                }
            }
        }.padding(17).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func card(_ item: ComponentJSON, kind: AreaComponentCard.Kind) -> some View {
        let duplicate = client.installations.contains { $0.fieldID != item.fieldID && $0.componentName == item.componentName }
        let detail = duplicate && item.canJoinArea ? item.sourceLabel : item.componentSummary
        return AreaComponentCard(name: item.componentName, detail: detail, icon: item.componentSymbol, kind: kind,
                                 invalid: !item.canJoinArea, package: item,
                                 focusID: (kind == .remove ? "remove-" : "add-") + item.fieldID, selection: $focused) {
            guard pending == nil, let revision = client.revision else { return }
            if kind == .remove && client.bindings.contains(where: { $0.text("installation") == item.fieldID }) {
                removalRevision = revision
                removing = item
            } else { change(item, joined: kind == .add, at: revision) }
        }
        .disabled(pending != nil || client.busy || !client.supportsMembership)
    }

    private func change(_ item: ComponentJSON, joined: Bool, at revision: Int) {
        guard pending == nil, !client.busy else { return }
        let previous = client.members.firstIndex(of: item) ?? 0
        pending = item.fieldID
        failure = nil
        Task {
            defer { pending = nil }
            do {
                try await client.setMembership(item, joined: joined, at: revision)
                pending = nil
                let members = client.members
                await Task.yield()
                if joined { focused = "remove-" + item.fieldID }
                else if !members.isEmpty { focused = "remove-" + members[min(previous, members.count - 1)].fieldID }
                else { focused = "add-" + item.fieldID }
            } catch { failure = L10n.error(error.localizedDescription) }
        }
    }
}

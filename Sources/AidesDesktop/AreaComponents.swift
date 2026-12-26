import AidesCore
import SwiftUI

struct AreaComponentsSection: View {
    let workspace: Workspace
    let area: Area
    let manage: () -> Void
    let client: ComponentClient
    @ViewState private var changing = false
    @ViewState private var failure: String?

    init(workspace: Workspace, area: Area, client: ComponentClient? = nil, browse: @escaping () -> Void) {
        self.workspace = workspace
        self.area = area
        self.manage = browse
        let management = client ?? ComponentClient(workspace: workspace, area: area.id)
        self.client = management
    }

    var body: some View {
        Section {
            Button(action: manage) {
                HStack {
                    Text(L10n.text("Manage components"))
                    Spacer()
                    Text(verbatim: client.revision == nil ? "—" : String(client.members.count))
                        .foregroundStyle(DesktopSecondary()).monospacedDigit()
                    Image(systemName: "chevron.right").desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }.frame(minHeight: 30).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!client.supportsMembership || client.busy)
            .accessibilityIdentifier("area-component-management")
            AreaComponentSwitch(enabled: Binding(get: { client.areaEnabled }, set: { enabled in
                guard !client.busy, !changing, let revision = client.revision, let session = ChatSession(workspace) else { return }
                failure = nil
                changing = true
                Task {
                    defer { changing = false }
                    guard session == ChatSession(workspace), client.area == area.id else { return }
                    do { try await client.setAreaEnabled(enabled, at: revision) }
                    catch { failure = L10n.error(error.localizedDescription) }
                }
            }), available: client.supportsMembership, failure: failure ?? client.message ?? (client.revision != nil && !client.supportsMembership ?
                L10n.text("Update the App Server to manage Area components.") : nil)) {
                failure = nil
                Task { await client.refresh(force: true) }
            }
            .disabled(client.busy)
        }
        .disabled(changing)
        .preference(key: SettingsBusyKey.self, value: changing || client.busy)
        .onChange(of: ChatSession(workspace)) { failure = nil }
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
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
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
    let browse: (() -> Void)?
    var joinedPosition: Binding<ScrollPosition> = .constant(ScrollPosition(edge: .top))
    var availablePosition: Binding<ScrollPosition> = .constant(ScrollPosition(edge: .top))
    var activate: ((ComponentJSON) -> Void)? = nil
    @Environment(\.desktopTypography) private var typography
    @ViewState private var failure: String?
    @ViewState private var removing: ComponentJSON?
    @ViewState private var removalRevision: Int?
    @ViewState private var pending: String?
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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
                        ScrollView {
                            VStack(spacing: 0) {
                                joinedContent.padding(14)
                                Divider()
                                availableContent(layout).padding(14)
                            }
                        }.scrollPosition(availablePosition)
                    } else {
                        HStack(spacing: 0) {
                            ScrollView { joinedContent.padding(14) }.scrollPosition(joinedPosition)
                                .frame(width: layout.sidebar)
                            Divider()
                            ScrollView { availableContent(layout).padding(17) }.scrollPosition(availablePosition)
                        }
                    }
                }
            }
            if !client.areaEnabled {
                Text(L10n.text("Components are paused in this Area."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .componentArtwork(client: client)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("context-area-members")
        .preference(key: SettingsBusyKey.self, value: pending != nil || removing != nil || client.busy)
        .alert(L10n.text("Remove from Area?"), isPresented: Binding(get: { removing != nil },
            set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button(L10n.text("Remove"), role: .destructive) {
                if let revision = removalRevision { remove(item, at: revision) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { item in
            Text(item.componentName + " · " + area.name + "\n" +
                 L10n.text("Bindings, dependent permissions and automations in this Area will be removed. The installation, data and other Areas are kept."))
        }
    }

    private var joinedContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Added to this Area")).desktopUIFont(.headline)
            LazyVStack(alignment: .leading, spacing: 8) {
                if client.members.isEmpty {
                    Text(L10n.text("Choose from Workspace components.")).foregroundStyle(DesktopSecondary())
                }
                ForEach(client.members, id: \.fieldID) { item in
                    card(item, kind: .remove)
                }
            }.padding(3)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func availableContent(_ layout: AreaComponentLayout) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("Workspace components")).desktopUIFont(.headline)
            if client.installations.isEmpty {
                ContentUnavailableView {
                    Label(L10n.text("No components added"), systemImage: "square.stack.3d.up")
                } actions: {
                    if let browse {
                        Button(L10n.text("Browse official catalog"), action: browse).buttonStyle(.desktopFlatProminent)
                    } else {
                        Text(L10n.text("Install components in Component Center, then return here."))
                    }
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12),
                                         count: layout.columns), spacing: 12) {
                    ForEach(client.installations, id: \.fieldID) { item in
                        card(item, kind: client.isMember(item) ? .added : .add)
                    }
                }.padding(3)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card(_ item: ComponentJSON, kind: AreaComponentCard.Kind) -> some View {
        let duplicate = client.installations.contains { $0.fieldID != item.fieldID && $0.componentName == item.componentName }
        let detail = duplicate && item.canJoinArea ? item.sourceLabel : item.componentSummary
        return AreaComponentCard(name: item.componentName, detail: detail, icon: item.componentSymbol, kind: kind,
                                 invalid: !item.canJoinArea, package: item,
                                 focusID: (kind == .remove ? "remove-" : "add-") + item.fieldID, selection: $focused) {
            guard pending == nil, let revision = client.revision else { return }
            if kind == .remove {
                removalRevision = revision
                removing = item
            } else if kind == .add, item.canJoinArea, client.areaEnabled,
                      client.installations.contains(item), !client.isMember(item) {
                activate?(item)
            }
        }
        .disabled(pending != nil || client.busy || !client.supportsMembership || (kind == .add && (!client.areaEnabled || activate == nil)))
    }

    private func remove(_ item: ComponentJSON, at revision: Int) {
        guard pending == nil, !client.busy, client.area == area.id, client.isMember(item) else { return }
        let previous = client.members.firstIndex(of: item) ?? 0
        pending = item.fieldID
        failure = nil
        Task {
            defer { pending = nil }
            do {
                try await client.setMembership(item, joined: false, at: revision)
                pending = nil
                let members = client.members
                await Task.yield()
                if !members.isEmpty { focused = "remove-" + members[min(previous, members.count - 1)].fieldID }
                else { focused = "add-" + item.fieldID }
            } catch { failure = L10n.error(error.localizedDescription) }
        }
    }
}

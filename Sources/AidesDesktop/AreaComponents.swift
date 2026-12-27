import AidesCore
import SwiftUI

extension ComponentClient {
    /// The member grid and the add session must agree on one unambiguous
    /// directory before deriving the complement of the member list.
    var membershipProjectionComplete: Bool {
        guard supportsMembership, let revision, revision >= 0 else { return false }
        var ids = Set<String>()
        return installations.allSatisfy { item in
            !item.fieldID.isEmpty && ids.insert(item.fieldID).inserted && AreaComponentActivation.validMembers(item)
        }
    }
}

/// A missing projection is never a verified empty Area. Keep actual members
/// reachable for inspection or removal even on a restricted legacy host.
@MainActor
struct AreaMemberDirectory {
    let members: [ComponentJSON]
    let issue: String?
    let loading: Bool
    let canAdd: Bool

    init(client: ComponentClient, area: UUID, workspaceID: UUID?) {
        let catalogID = UUID(uuidString: client.catalog?.text("workspaceID") ?? "")
        let matches = client.area == area && client.project == nil &&
            (workspaceID == nil || client.revision == nil || catalogID == workspaceID)
        let ready = matches && client.revision != nil
        let complete = ready && client.membershipProjectionComplete
        let visible = ready && (complete || !client.supportsMembership) ? client.members : []
        members = visible
        loading = matches && client.revision == nil && client.message == nil
        canAdd = complete && client.areaEnabled && !client.busy
        if !matches {
            issue = L10n.text("Reload before saving.")
        } else if let error = client.message {
            issue = error
        } else if ready && (!complete || !client.areaEnabled || visible.contains(where: { client.isPaused($0) })) {
            issue = ComponentClient.hostUpdateHint
        } else {
            issue = nil
        }
    }
}

struct AreaComponentsSection: View {
    let workspace: Workspace
    let area: Area
    let client: ComponentClient
    var position: Binding<ScrollPosition> = .constant(ScrollPosition(edge: .top))
    let manage: (ComponentJSON) -> Void

    @ViewState private var presentingAdd = false
    @ViewState private var addOwner: ComponentUpdateHost?
    @ViewState private var listHeight: CGFloat = 0
    @FocusState private var addFocused: Bool
    @AccessibilityFocusState private var addAccessibilityFocused: Bool

    private var directory: AreaMemberDirectory {
        AreaMemberDirectory(client: client, area: area.id, workspaceID: workspace.currentWorkspaceID)
    }

    var body: some View {
        let current = directory
        let host = ComponentUpdateHost.current(workspace)
        VStack(alignment: .leading, spacing: 16) {
            Button {
                guard !presentingAdd, host != nil, host == ComponentUpdateHost.current(workspace),
                      directory.canAdd else { return }
                addOwner = host
                presentingAdd = true
            } label: {
                Text(ccText("Add installed components to this Area", "添加已安装组件到此区域"))
                    .desktopUIFont(.body)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!current.canAdd || host == nil)
            .focusable(true, interactions: .activate)
            .focused($addFocused)
            .accessibilityFocused($addAccessibilityFocused)
            .accessibilityIdentifier("area-add-components")

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let issue = current.issue {
                        Text(verbatim: issue).foregroundStyle(DesktopWarning())
                            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                        Button(L10n.text("Reload")) {
                            guard host != nil, host == ComponentUpdateHost.current(workspace), !client.busy else { return }
                            Task { await client.refresh(force: true) }
                        }
                        .buttonStyle(.desktopFlat)
                        .disabled(host == nil || client.busy)
                    } else if current.loading {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else if current.members.isEmpty {
                        Text(ccText("No components in this Area yet.", "此领域还没有组件。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("area-components-empty")
                    }
                    if !current.members.isEmpty {
                        AreaCardGrid(installations: client.installations) {
                            ForEach(current.members, id: \.fieldID) { item in
                                let key = ContextInstallation(item)
                                AreaComponentCard(item: item, mode: .member(
                                    workspace: workspace, area: area, client: client,
                                    settings: {
                                        guard !presentingAdd, host != nil, host == ComponentUpdateHost.current(workspace),
                                              !client.busy, key.resolve(in: client) == item else { return }
                                        manage(item)
                                    },
                                    removed: {
                                        guard host == ComponentUpdateHost.current(workspace) else { return }
                                        focusAdd()
                                    }
                                ))
                                .id(key)
                            }
                        }
                    }
                }
                // The client drops old data before reading a newer revision.
                // Retain only the scroll extent while it verifies the new grid.
                .frame(maxWidth: .infinity, minHeight: current.loading ? listHeight : nil, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if !current.loading { listHeight = height }
                }
                .padding(.vertical, 3)
            }
            .scrollPosition(position)
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("context-area-members")
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: client.busy) }
        .onChange(of: host) { invalidatePresentation() }
        .onChange(of: area.id) { invalidatePresentation() }
        .sheet(isPresented: $presentingAdd, onDismiss: {
            guard !presentingAdd, let owner = addOwner else { return }
            addOwner = nil
            if owner == ComponentUpdateHost.current(workspace) { focusAdd() }
        }) {
            AreaAddSheet(workspace: workspace, area: area, client: client)
        }
    }

    private func invalidatePresentation() {
        listHeight = 0
        addOwner = nil
        presentingAdd = false
    }

    private func focusAdd() {
        guard !presentingAdd, directory.canAdd, ComponentUpdateHost.current(workspace) != nil else { return }
        addFocused = true
        addAccessibilityFocused = true
    }
}

/// These destinations already open feature settings on a single click. Keep
/// every shortcut on that same guarded route, never on the adjacent removal.
struct AreaFeatureShortcut: ViewModifier {
    static var title: String { ccText("Manage features", "管理功能") }
    let open: () -> Void
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(TapGesture(count: 2).onEnded { if enabled { open() } })
            .contextMenu { Button(Self.title, action: open).disabled(!enabled) }
            .accessibilityAction(named: Text(Self.title)) { if enabled { open() } }
    }
}

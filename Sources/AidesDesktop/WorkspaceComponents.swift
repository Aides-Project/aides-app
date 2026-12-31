import AidesCore
import AppKit
import SwiftUI

/// Only the inspector sheet owns a review. The parent window keeps the original
/// chat, Area, settings draft and workspace lifetime while the center is open.
struct WorkspaceComponents: View {
    let workspace: Workspace
    @Binding var review: OfficialInstallRequest?
    @Environment(DesktopUpdates.self) private var updates: DesktopUpdates?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.componentSetupNavigation) private var navigation
    @ViewState private var model: CenterModel
    @ViewState private var overlay = false
    @ViewState private var managing = false
    @ViewState private var focusToken = 0
    @ViewState private var installedID: String?
    @ViewState private var refresh = 0
    @ViewState private var host: ComponentUpdateHost?
    @ViewState private var acceptsPreload: Bool
    @ViewState private var loadedGeneration: Int?
    private let remember: ((CenterPage) -> Void)?
    private let draft: ((String) -> Void)?
    private let preferred: CGSize

    init(workspace: Workspace, review: Binding<OfficialInstallRequest?>, client: ComponentClient? = nil,
         model: CenterModel? = nil, initialPage: CenterPage = .discover, area: UUID? = nil,
         remember: ((CenterPage) -> Void)? = nil, draft: ((String) -> Void)? = nil) {
        self.workspace = workspace
        _review = review
        let center = model ?? CenterModel(workspace: workspace,
                                         client: client ?? ComponentClient(workspace: workspace, area: nil))
        if model == nil {
            center.start(on: initialPage)
            center.sourceArea = area
        }
        self.remember = remember
        self.draft = draft
        _model = ViewState(initialValue: center)
        _acceptsPreload = ViewState(initialValue: center.catalog != nil)
        _host = ViewState(initialValue: ComponentUpdateHost.current(workspace))
        preferred = CenterLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow)
    }

    private func closeOverlay() { overlay = false; focusToken = 0 }
    private func escape() {
        if review != nil { return }
        if overlay { closeOverlay() }
        else if model.current != nil && model.canBack { model.back() }
        else if !model.searchText.isEmpty { model.search("") }
        else { dismiss() }
    }

    private var awaitingCatalog: Bool {
        model.catalog == nil && (loadedGeneration == nil || model.loading)
    }

    var body: some View {
        let icons = model.catalog != nil && model.connected
            ? model.media.listingIcons(scale: displayScale > 1 ? 2 : 1) : []
        ManagementShell(drawer: $overlay, onEscape: escape, onFind: { focusToken += 1 }) { width in
            CenterSidebar(width: width, focusToken: focusToken, closeOverlay: closeOverlay, escape: escape)
        } toolbar: { layout in
            ManagementToolbar(
                compact: layout.compact, title: model.title, showSidebar: { overlay = true }, done: { dismiss() },
                back: model.back, forward: model.forward, canBack: model.canBack, canForward: model.canForward,
                identifier: "component-center",
                information: model.page == .sources ? nil :
                    (L10n.text("Workspace and Sources"), { model.navigate(.sources) })
            )
            if let issue = model.uninstallIssue {
                SettingsActions {
                    Text(verbatim: issue)
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopWarning())
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Button(L10n.text("OK")) { model.uninstallIssue = nil }
                        .buttonStyle(.desktopFlat)
                }
                .padding(.horizontal, layout.inset)
                .padding(.vertical, 8)
                .accessibilityIdentifier("component-center-uninstall-issue")
            }
        } content: { layout in
            if !model.connected && model.page != .sources {
                ScrollView {
                    CenterConnectionRecovery().padding(layout.inset)
                }
            } else {
                ManagementScroll(layout: layout, destination: model.navigationID,
                                 offset: Binding(get: { model.offset }, set: { model.offset = $0 })) {
                    pages(layout)
                }
            }
        }
        .managementSheetSize(preferred)
        .onChange(of: overlay) { if !overlay { focusToken = 0 } }
        .environment(model).environment(model.media)
        .environment(\.componentArtworkPending, awaitingCatalog)
        .onChange(of: displayScale, initial: true) { model.artworkScale = displayScale > 1 ? 2 : 1 }
        .onAppear {
            model.presentReview = { target in if review == nil { review = target } }
            model.draft = draft
        }
        .onDisappear {
            if ComponentUpdateHost.current(workspace) == host { remember?(model.lastPage) }
            model.presentReview = nil
            model.draft = nil
            model.reset()
        }
        .task(id: icons, priority: .utility) {
            await model.media.warmListingIcons(icons)
        }
        .componentRefresh(workspace, client: model.client, blocked: review != nil || model.checking,
                          generation: refresh, read: refreshContent)
        .onChange(of: updates?.noticeStamp) { refresh += 1 }
        .onChange(of: model.locale) { refresh += 1 }
        .onChange(of: workspace.connectionRevision) {
            installedID = nil
            review = nil
            model.reset()
            loadedGeneration = nil
            refresh += 1
        }
        .onChange(of: ComponentUpdateHost.current(workspace)) { _, latest in
            host = latest
            installedID = nil
            review = nil
            closeOverlay()
            model.reset()
            loadedGeneration = nil
            refresh += 1
        }
        .sheet(item: $review, onDismiss: { model.resume(); refresh += 1 }) { target in
            OfficialInstallSheet(workspace: workspace, target: target, onInstalled: { installedID = $0 }) { area in
                navigation?.open(area, .dashboard)
            }.environment(model.media)
        }
        .onPreferenceChange(SettingsBusyKey.self) { managing = $0 }
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: review != nil || managing || model.client.busy)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-component-manager")
    }

    private func refreshContent() async {
        let generation = refresh
        // Only a catalog supplied before presentation may skip the initial read.
        // A live read publishes its catalog before notices and media finish, so
        // cancellation can leave a visible catalog without a completed generation.
        if acceptsPreload {
            acceptsPreload = false
            if generation == 0 && model.catalog != nil {
                loadedGeneration = generation
                return
            }
        }
        model.artworkScale = displayScale > 1 ? 2 : 1
        await model.load(ifChanged: loadedGeneration == generation, onCatalog: revealInstallation)
        guard !Task.isCancelled else { return }
        loadedGeneration = generation
        // Index failure still permits returning to the local installation.
        if model.catalog == nil { revealInstallation() }
    }

    private func revealInstallation() {
        guard !Task.isCancelled, let id = installedID else { return }
        installedID = nil
        if let row = model.installed.first(where: { $0.installation?.fieldID == id }) {
            model.open(row, tab: .manage)
        } else { model.navigate(.installed) }
    }

    @ViewBuilder private func pages(_ layout: CenterLayout) -> some View {
        if let current = model.current {
            CenterDetail(item: current, width: layout.bodyWidth).id(current.id)
        } else if [.installed, .updates, .sources].contains(model.page) {
            CenterWorkspacePages(width: layout.bodyWidth)
        } else if awaitingCatalog {
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
        } else {
            CenterBrowse(width: layout.bodyWidth, windowWidth: layout.width)
        }
    }
}

extension CenterModel {
    var connectionStatus: String {
        if workspace.isConnectionBusy { return L10n.text("Connecting…") }
        if workspace.hasPendingTransition { return L10n.text("Workspace switch pending") }
        if workspace.localRecovery != nil { return L10n.text("Pairing required") }
        return connected ? L10n.text("Connected") : L10n.text("Disconnected", id: "workspaceComponents.disconnected")
    }

    // Pending switches and lost local pairings require their own recovery UI.
    var canRetryConnection: Bool {
        !connected && workspace.finishedInitialRestore && !workspace.isConnectionBusy &&
            !workspace.hasPendingTransition && workspace.localRecovery == nil && !workspace.isPreview
    }
}

struct CenterConnectionRecovery: View {
    @Environment(CenterModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            if model.workspace.isConnectionBusy { ProgressView().controlSize(.small) }
            else {
                Image(systemName: "wifi.slash").desktopUIFont(.largeTitle)
                    .foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
            }
            Text(verbatim: model.hostName).desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: model.connectionStatus).desktopUIFont(.body, weight: .medium)
            if !model.workspace.isConnectionBusy {
                Text(L10n.text("Reconnect in Settings → Server to manage components.", id: "workspaceComponents.reconnectInSettingsServerToManageComponents"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if model.canRetryConnection {
                    Button(L10n.text("Reconnect")) {
                        Task {
                            guard model.canRetryConnection else { return }
                            await model.workspace.retryConnection()
                        }
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(model.workspace.isWorking)
                    .accessibilityIdentifier("component-center-reconnect")
                } else {
                    Button(L10n.text("Back to workspace")) { dismiss() }
                        .buttonStyle(.desktopFlat)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.center)
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity)
    }
}

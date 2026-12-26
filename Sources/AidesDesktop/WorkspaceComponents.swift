import AidesCore
import AppKit
import SwiftUI

struct CenterLayout {
    let width: CGFloat
    let height: CGFloat
    let sidebar: CGFloat
    let inset: CGFloat
    var compact: Bool { sidebar == 0 }
    var bodyWidth: CGFloat { max(1, width - sidebar - inset * 2) }

    init(size: CGSize, font: CGFloat) {
        width = size.width
        height = size.height
        let extra = max(0, font - 13)
        sidebar = width <= 570 + extra * 14 ? 0 : min(226, max(176, (width * 0.195).rounded() + extra * 3))
        inset = width < 705 ? 16 : width < 980 ? 22 : 38
    }

    @MainActor static func preferred(_ parent: NSWindow?) -> CGSize {
        let area = (parent?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1200, height: 840)
        let window = parent?.contentLayoutRect.size ?? area
        return CGSize(width: max(300, min(1160, area.width - 32, window.width - 24)),
                      height: max(260, min(780, area.height - 54, window.height - 24)))
    }
}

/// Only the inspector sheet owns a review. The parent window keeps the original
/// chat, Area, settings draft and workspace lifetime while the center is open.
struct WorkspaceComponents: View {
    let workspace: Workspace
    @Binding var review: OfficialInstallRequest?
    @Environment(DesktopUpdates.self) private var updates: DesktopUpdates?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.componentSetupNavigation) private var navigation
    @Environment(\.desktopTypography) private var type
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ViewState private var model: CenterModel
    @ViewState private var overlay = false
    @ViewState private var focusToken = 0
    @ViewState private var position = ScrollPosition(edge: .top)
    @ViewState private var installedID: String?
    @ViewState private var refresh = 0
    @ViewState private var host: ComponentUpdateHost?
    @ViewState private var rendered = false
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

    var body: some View {
        let icons = model.catalog != nil && model.connected
            ? model.media.listingIcons(scale: displayScale > 1 ? 2 : 1) : []
        GeometryReader { geometry in
            let layout = CenterLayout(size: geometry.size, font: type.uiSize)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if !layout.compact { sidebar(layout.sidebar) }
                    mainPane(layout)
                }
                .allowsHitTesting(!overlay).disabled(overlay).accessibilityHidden(overlay)
                if overlay && layout.compact {
                    Color.black.opacity(opaque ? 0.65 : 0.20)
                        .onTapGesture { closeOverlay() }.accessibilityHidden(true)
                    sidebar(min(208 + max(0, type.uiSize - 13) * 5, layout.width - 36))
                        .accessibilityAddTraits(.isModal)
                }
            }
            .background(DesktopSurface.content(in: scheme))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .onChange(of: layout.compact) { closeOverlay() }
            .background {
                Button("") {
                    if layout.compact { overlay = true }
                    focusToken += 1
                }.keyboardShortcut("f").frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
            .onExitCommand(perform: escape)
        }
        .frame(minWidth: 300, idealWidth: preferred.width, maxWidth: .infinity,
               minHeight: 260, idealHeight: preferred.height, maxHeight: .infinity)
        .presentationSizing(.fitted)
        .environment(model).environment(model.media)
        .environment(\.componentArtworkPending, model.loading && model.catalog == nil)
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
        .task(id: refresh) {
            if !rendered && model.catalog != nil { rendered = true; return }
            rendered = true
            model.artworkScale = displayScale > 1 ? 2 : 1
            await model.load {
                guard let id = installedID else { return }
                installedID = nil
                if let row = model.installed.first(where: { $0.installation?.fieldID == id }) {
                    model.open(row, tab: .manage)
                } else { model.navigate(.installed) }
            }
        }
        .onChange(of: updates?.noticeStamp) { if review == nil { refresh += 1 } }
        .onChange(of: model.locale) { refresh += 1 }
        .onChange(of: workspace.state.revision) {
            if review == nil && !model.checking && !model.client.busy { refresh += 1 }
        }
        .onChange(of: ComponentUpdateHost.current(workspace)) { _, latest in
            host = latest
            installedID = nil
            review = nil
            closeOverlay()
            model.reset()
            refresh += 1
        }
        .sheet(item: $review, onDismiss: { model.resume(); refresh += 1 }) { target in
            OfficialInstallSheet(workspace: workspace, target: target, onInstalled: { installedID = $0 }) { area in
                navigation?.open(area, .dashboard)
            }.environment(model.media)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-component-manager")
    }

    private func sidebar(_ width: CGFloat) -> some View {
        CenterSidebar(width: width, focusToken: focusToken, closeOverlay: closeOverlay, escape: escape)
    }

    private func mainPane(_ layout: CenterLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CenterToolbar(compact: layout.compact, showSidebar: { overlay = true }, done: { dismiss() })
            if !model.connected && model.page != .sources {
                ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash",
                    description: Text(L10n.text("Reconnect in Settings → Server to manage components.")))
            } else {
                ScrollView {
                    pages(layout)
                        .frame(width: layout.bodyWidth, alignment: .topLeading)
                        .padding(.top, 4).padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                }
                .scrollPosition($position)
                .onScrollGeometryChange(for: CGFloat.self) { max(0, $0.contentOffset.y) } action: { _, offset in
                    model.offset = offset
                }
                .onChange(of: model.navigationID) { position.scrollTo(y: model.offset) }
                .scrollBounceBehavior(.basedOnSize)
            }
        }.frame(width: max(1, layout.width - layout.sidebar), height: layout.height, alignment: .topLeading)
    }

    @ViewBuilder private func pages(_ layout: CenterLayout) -> some View {
        if let current = model.current {
            CenterDetail(item: current, width: layout.bodyWidth).id(current.id)
        } else if [.installed, .updates, .sources].contains(model.page) {
            CenterWorkspacePages(width: layout.bodyWidth)
        } else if (!rendered || model.loading) && model.catalog == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
        } else {
            CenterBrowse(width: layout.bodyWidth, windowWidth: layout.width)
        }
    }
}

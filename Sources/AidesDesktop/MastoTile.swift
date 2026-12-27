import AidesCore
import SwiftUI

/// No page load or scheduled fetch. Only a deliberate visit to the native View
/// can update the bookmark event. The draft store exposes a count to this card.
struct MastoTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.appearsActive) private var active
    @Environment(\.scenePhase) private var phase
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @ViewState private var couldNotOpen = false

    private var online: Bool {
        !workspace.isPreview && ChatSession(workspace) != nil &&
            workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID")
    }

    var body: some View {
        let connected = online
        let foreground = active && phase == .active
        let state = connected && foreground ? snapshot() : nil
        let face = MastoTileFace(title: dashboardTitle ?? title, size: size, presentation: presentation,
                                 locale: L10n.locale, chinese: DesktopLocalization.shared.language.resolved == .simplifiedChinese)
        Group {
            if case .checked(let event) = state?.bookmarks {
                // Only the presentation changes at the cutoff. Do not touch the draft store again.
                TimelineView(.explicit([event.completed, event.expiry])) { context in
                    card(face.model(state, online: connected, active: foreground,
                                    couldNotOpen: couldNotOpen, now: context.date), canOpen: true)
                }
            } else {
                card(face.model(state, online: connected, active: foreground,
                                couldNotOpen: couldNotOpen, now: .now), canOpen: state != nil)
            }
        }
        .onChange(of: client.epoch) { couldNotOpen = false }
        .privacySensitive()
    }

    private func card(_ model: WidgetFaceModel, canOpen: Bool) -> some View {
        let destination: (() -> Void)? = canOpen ? { self.open() } : nil
        return WidgetFace(model: model, open: destination) {
            ComponentSourceButton(workspace: workspace, client: client, binding: binding)
        }
    }

    private func open() {
        guard active, phase == .active else { return }
        couldNotOpen = !online || client.mastoTileAccess(binding) == nil || !navigate("mastodon")
    }

    private func snapshot() -> MastoTileState? {
        client.mastoTileState(binding, online: online) {
            MastoDrafts.shared.count(client: client, binding: binding)
        }
    }
}

/// Project only the already authorized local event and draft count. Bookmark
/// and draft permissions are independent, so one can be available without the other.
struct MastoTileFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?
    let locale: Locale
    let chinese: Bool

    private func text(_ english: String, _ simplified: String) -> String { chinese ? simplified : english }

    func model(_ snapshot: MastoTileState?, online: Bool, active: Bool,
               couldNotOpen: Bool, now: Date) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation)
        }
        guard online else { return status(.offline, text("Offline", "离线")) }
        guard active else { return status(.denied, text("Local status hidden", "本机状态已隐藏")) }
        guard let snapshot else {
            return status(.denied, text("Check the connection and view in Area Settings.",
                                        "请在领域设置中检查连接和对应页面。"))
        }
        guard !couldNotOpen else {
            return status(.error, text("Can’t open the view. Check Area Settings.", "无法打开页面，请检查领域设置。"))
        }

        let bookmarks = text("Bookmarks", "收藏")
        let drafts = WidgetFaceRow(title: text("Drafts on this Mac", "本机待发草稿"),
                                   value: snapshot.pending?.formatted(.number.locale(locale)) ?? text("Unavailable", "暂不可用"))
        let row: WidgetFaceRow
        let state: WidgetFaceState
        switch snapshot.bookmarks {
        case .notAllowed:
            state = .denied
            row = .init(title: bookmarks, value: text("Access off", "未授权"))
        case .notChecked:
            state = .empty
            row = .init(title: bookmarks, value: text("Not checked", "尚未查看"),
                        detail: text("Open Bookmarks to refresh.", "打开收藏以刷新。"))
        case let .checked(event) where event.completed <= now && now < event.expiry:
            let date = event.completed.formatted(.dateTime.locale(locale).month().day().hour().minute())
            let label: String
            (state, label) = switch event.refresh {
            case .updated: (.normal, text("Bookmarks checked", "已查看收藏"))
            case .partial: (.normal, text("Partial bookmark refresh", "收藏已部分刷新"))
            case .offline: (.offline, text("Offline", "离线，未刷新"))
            case .limited: (.error, text("Rate limited", "刷新已限流"))
            case .stale: (.error, text("May be stale", "收藏可能已变化"))
            case .failed: (.error, text("Refresh failed", "刷新失败"))
            }
            row = state == .normal
                ? .init(title: label, value: date)
                : .init(title: bookmarks, value: label, detail: date)
        case .expired, .checked:
            state = .expired
            row = .init(title: bookmarks, value: text("Expired", "状态已过期"),
                        detail: text("Open Bookmarks to refresh.", "打开收藏以刷新。"))
        }

        if snapshot.pending == nil && state != .normal {
            let summary = state == .empty ? text("Open Bookmarks to refresh.", "打开收藏以刷新。")
                : text("Bookmarks " + row.value.lowercased(), "收藏" + row.value)
            return status(state, summary + "\n" + text("Drafts unavailable", "本机草稿数暂不可用"))
        }
        let rows = state == .denied || state == .empty ? [drafts, row] : [row, drafts]
        return WidgetFaceModel(title: title, size: size, rows: rows, presentation: presentation)
    }
}

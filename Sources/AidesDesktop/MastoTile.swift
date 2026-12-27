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
    @ViewState private var couldNotOpen = false

    private var online: Bool {
        !workspace.isPreview && ChatSession(workspace) != nil &&
            workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: title).desktopUIFont(.title3, weight: .semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ComponentSourceButton(workspace: workspace, client: client, binding: binding)
            }
            if !online {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
            } else if !active || phase != .active {
                Label(ccText("Local status hidden", "本机状态已隐藏"), systemImage: "lock")
                    .foregroundStyle(DesktopSecondary())
            } else if let state = snapshot() {
                bookmarks(state.bookmarks)
                    .accessibilityIdentifier("mastodon-widget-bookmarks")
                if let pending = state.pending {
                    let number = pending.formatted(.number.locale(L10n.locale))
                    LabeledContent(ccText("Pending drafts on this Mac", "本机待发草稿")) {
                        Text(verbatim: number).monospacedDigit().desktopUIFont(.headline)
                    }
                    .accessibilityIdentifier("mastodon-widget-drafts")
                } else {
                    Text(ccText("Draft count unavailable on this Mac.", "暂时无法获取本机草稿数。"))
                        .foregroundStyle(DesktopSecondary())
                }
                Button(L10n.text("Open view")) {
                    couldNotOpen = !online || client.mastoTileAccess(binding) == nil || !navigate("mastodon")
                }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("mastodon-widget-open")
                if couldNotOpen {
                    Text(ccText("Couldn’t open the view. Check its connection in Area Settings.", "无法打开页面，请在领域设置中检查连接。"))
                        .foregroundStyle(DesktopWarning())
                }
            } else {
                Text(ccText("Check the Mastodon connection and enable its matching view in Area Settings.",
                            "请在领域设置中检查 Mastodon 连接，启用与此小组件匹配的页面。"))
                    .foregroundStyle(DesktopSecondary())
            }
        }
        .onChange(of: client.epoch) { couldNotOpen = false }
        .privacySensitive()
        .fixedSize(horizontal: false, vertical: true)
    }

    private func snapshot() -> MastoTileState? {
        client.mastoTileState(binding, online: online) {
            MastoDrafts.shared.count(client: client, binding: binding)
        }
    }

    @ViewBuilder private func bookmarks(_ state: MastoTileState.Bookmarks) -> some View {
        switch state {
        case .notAllowed:
            Label(ccText("Bookmark access is off", "未授权查看收藏"), systemImage: "lock")
        case .notChecked:
            Text(ccText("Open Bookmarks in the view to check them on this Mac.",
                        "请打开页面中的收藏，在本机查看最新状态。"))
        case .expired:
            expired
        case let .checked(event):
            // Only the presentation changes at the cutoff. No storage or service reads.
            TimelineView(.explicit([event.completed, event.expiry])) { context in
                if context.date >= event.expiry {
                    expired
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(event.refresh.label, systemImage: "bookmark")
                        Text(verbatim: event.completed.formatted(.dateTime.locale(L10n.locale)
                            .month().day().hour().minute()))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }.accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var expired: some View {
        Label(ccText("Bookmark status expired. Check again in the view.", "收藏状态已过期，请在页面中重新查看。"),
              systemImage: "clock")
    }
}

private extension MastoTileState.Refresh {
    var label: String {
        switch self {
        case .updated: ccText("Bookmarks refreshed on this Mac", "本机收藏已刷新")
        case .partial: ccText("Bookmarks partially refreshed", "收藏已部分刷新")
        case .offline: ccText("Offline. Bookmarks not refreshed.", "离线，收藏未刷新")
        case .limited: ccText("Too many requests. Check bookmarks later.", "收藏刷新已限流")
        case .stale: ccText("Bookmarks may have changed", "收藏可能已变化")
        case .failed: ccText("Couldn’t refresh bookmarks", "收藏刷新失败")
        }
    }
}

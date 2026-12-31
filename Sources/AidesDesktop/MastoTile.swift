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
        let language = MastoNativeWords.display(for: client).language
        let locale = client.componentPreferences == nil ? L10n.locale : language.resolved.locale
        let face = MastoTileFace(title: dashboardTitle ?? title, size: size, presentation: presentation,
                                 locale: locale, language: language)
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
    let language: AppLanguage

    func model(_ snapshot: MastoTileState?, online: Bool, active: Bool,
               couldNotOpen: Bool, now: Date) -> WidgetFaceModel {
        func status(_ state: WidgetFaceState, _ message: String) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation, language: language)
        }
        guard online else {
            return status(.offline, L10n.text("Offline", id: "component.masto.widget.offline", language: language))
        }
        guard active else {
            return status(.denied, L10n.text("Local status hidden", id: "component.masto.widget.hidden", language: language))
        }
        guard let snapshot else {
            return status(.denied, L10n.text("Check the connection and view in Area Settings.",
                id: "component.masto.widget.checkAccess", language: language))
        }
        guard !couldNotOpen else {
            return status(.error, L10n.text("Can’t open the view. Check Area Settings.",
                id: "component.masto.widget.unavailable", language: language))
        }

        let bookmarks = L10n.text("Bookmarks", id: "component.masto.bookmarks", language: language)
        let drafts = WidgetFaceRow(
            title: L10n.text("Drafts on this Mac", id: "component.masto.widget.drafts", language: language),
            value: snapshot.pending?.formatted(.number.locale(locale))
                ?? L10n.text("Unavailable", id: "component.masto.widget.noCount", language: language)
        )
        let row: WidgetFaceRow
        let state: WidgetFaceState
        let summary: String?
        switch snapshot.bookmarks {
        case .notAllowed:
            state = .denied
            summary = L10n.text("Bookmarks access off", id: "component.masto.widget.summary.access", language: language)
            row = .init(title: bookmarks, value: L10n.text("Access off",
                id: "component.masto.widget.accessOff", language: language))
        case .notChecked:
            state = .empty
            summary = L10n.text("Open Bookmarks to refresh.", id: "component.masto.widget.openBookmarks", language: language)
            row = .init(title: bookmarks,
                        value: L10n.text("Not checked", id: "component.masto.widget.unchecked", language: language),
                        detail: summary)
        case let .checked(event) where event.completed <= now && now < event.expiry:
            let date = event.completed.formatted(.dateTime.locale(locale).month().day().hour().minute())
            let label: String
            (state, label, summary) = switch event.refresh {
            case .updated:
                (.normal, L10n.text("Bookmarks checked", id: "component.masto.widget.checked", language: language), nil)
            case .partial:
                (.normal, L10n.text("Partial bookmark refresh", id: "component.masto.widget.partial", language: language), nil)
            case .offline:
                (.offline, L10n.text("Offline", id: "component.masto.widget.refreshOffline", language: language),
                 L10n.text("Bookmarks offline", id: "component.masto.widget.summary.offline", language: language))
            case .limited:
                (.error, L10n.text("Rate limited", id: "component.masto.widget.rateLimited", language: language),
                 L10n.text("Bookmarks rate limited", id: "component.masto.widget.summary.limited", language: language))
            case .stale:
                (.error, L10n.text("May be stale", id: "component.masto.widget.stale", language: language),
                 L10n.text("Bookmarks may be stale", id: "component.masto.widget.summary.stale", language: language))
            case .failed:
                (.error, L10n.text("Refresh failed", id: "component.masto.widget.failed", language: language),
                 L10n.text("Bookmarks refresh failed", id: "component.masto.widget.summary.failed", language: language))
            }
            row = state == .normal
                ? .init(title: label, value: date)
                : .init(title: bookmarks, value: label, detail: date)
        case .expired, .checked:
            state = .expired
            summary = L10n.text("Bookmarks expired", id: "component.masto.widget.summary.expired", language: language)
            row = .init(title: bookmarks, value: L10n.text("Expired", id: "component.masto.widget.expired", language: language),
                        detail: L10n.text("Open Bookmarks to refresh.",
                            id: "component.masto.widget.openBookmarks", language: language))
        }

        if snapshot.pending == nil, let summary {
            return status(state, summary + "\n" + L10n.text("Drafts unavailable",
                id: "component.masto.widget.noDrafts", language: language))
        }
        let rows = state == .denied || state == .empty ? [drafts, row] : [row, drafts]
        return WidgetFaceModel(title: title, size: size, rows: rows, presentation: presentation, language: language)
    }
}

import AidesCore
import SwiftUI

/// No separate directory or subscription. The page behind this sheet and the
/// activation review use exactly the same Area-scoped client.
struct AreaAddSheet: View {
    private let workspace: Workspace
    private let area: Area
    @ViewState private var session: AreaAddSession
    @ViewState private var position = ScrollPosition(edge: .top)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopPalette) private var palette

    init(workspace: Workspace, area: Area, client: ComponentClient) {
        self.init(workspace: workspace, area: area,
                  session: AreaAddSession(workspace: workspace, area: area, client: client))
    }

    init(workspace: Workspace, area: Area, session: AreaAddSession) {
        self.workspace = workspace
        self.area = area
        _session = ViewState(initialValue: session)
    }

    private var client: ComponentClient { session.client }

    private var review: Binding<AreaAddSession.Review?> {
        Binding(get: { session.review }, set: { next in
            if next == nil, let request = session.review { session.endReview(request, confirmed: false) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollPosition($position)
        }
        .padding(.bottom, 12)
        .frame(minWidth: 300, idealWidth: 760, maxWidth: .infinity, minHeight: 240, idealHeight: 540,
               maxHeight: .infinity, alignment: .topLeading)
        .presentationSizing(.fitted)
        .presentationBackground(palette.surface.color)
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("area-add-sheet")
        .managementFocusRestore(coveredBy: session.review != nil)
        .modalBackdropDismiss(disabled: session.review != nil) { done() }
        .task { if !session.ready { await session.reload() } }
        .onChange(of: client.epoch) { session.reconcile() }
        .onDisappear { if session.review == nil { session.close() } }
        .sheet(item: review, onDismiss: session.reviewDismissed) { request in
            AreaJoinReview(workspace: workspace, area: area, client: client, item: request.item, added: {
                session.endReview(request, confirmed: true)
            }, close: {
                session.endReview(request, confirmed: false)
            })
        }
    }

    private func done() {
        guard session.review == nil else { return }
        session.close()
        dismiss()
    }

    private var heading: some View {
        HStack(spacing: 12) {
            let title = L10n.text("Add components to “\(area.name)”")
            Text(verbatim: title)
                .desktopUIFont(.body, weight: .semibold)
                .lineLimit(2).truncationMode(.middle).help(title)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(L10n.text("Done"), action: done)
                .keyboardShortcut(.cancelAction)
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityIdentifier("area-add-done")
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 58)
    }

    @ViewBuilder private var content: some View {
        if !session.valid {
            Text(L10n.text("The workspace or Area changed. Close this window and try again."))
        } else if let error = client.message {
            issue(error)
        } else if client.revision == nil || !session.ready && session.refreshing {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else if !session.readable {
            issue(ComponentClient.hostUpdateHint)
        } else if client.installations.isEmpty {
            Text(L10n.text("No components installed. Install one in Component Center, then return here."))
        } else if !client.supportsActivation {
            issue(ComponentClient.hostUpdateHint)
        } else if !session.ready {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else {
            let candidates = session.candidates
            if candidates.isEmpty {
                if client.members.count == client.installations.count {
                    Text(L10n.text("All installed components are in this Area."))
                } else if client.installations.allSatisfy({ $0.isRetiredInstallation || client.isMember($0) }) {
                    Text(L10n.text("No other installed components can be added to this Area."))
                } else {
                    Text(L10n.text("Installations changed. Reopen this window to see new components."))
                }
            } else {
                AreaCardGrid(installations: client.installations) {
                    ForEach(candidates, id: \.fieldID) { item in
                        card(item)
                    }
                }
            }
        }
    }

    private func issue(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: message).foregroundStyle(DesktopWarning())
            Button(L10n.text("Reload")) { Task { await session.reload() } }
                .disabled(session.isProcessing || client.busy)
        }
    }

    private func card(_ item: ComponentJSON) -> some View {
        let key = AreaAddSession.Key(item)
        let added = session.added.contains(key) && client.isMember(item)
        let busy = session.busy(key)
        let pending = !added && !busy && session.needsReceipt(item)
        let failure = session.failures[key]
        let enabled = !pending && AreaComponentActivation.canAdd(client: client, item: item)
        return VStack(alignment: .leading, spacing: 6) {
            AreaComponentCard(item: item, mode: .candidate(
                added: added, busy: busy, enabled: enabled && failure == nil && !session.refreshing,
                add: { session.enqueue(item) }
            ))
            if !busy && !added {
                if let failure {
                    Text(verbatim: failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                if pending || (failure != nil && enabled) {
                    Button(pending ? L10n.text("Check result", id: "areaAddSheet.checkResult") : L10n.text("Try again")) {
                        session.enqueue(item)
                    }
                    .disabled(session.refreshing)
                    .accessibilityHint(item.componentName)
                } else if !enabled && item.canJoinArea {
                    Text(ComponentClient.hostUpdateHint).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }
}

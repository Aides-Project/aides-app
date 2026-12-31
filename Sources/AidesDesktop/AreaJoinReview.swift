import AidesCore
import SwiftUI

/// Only the existing activation form can attest to its confirmed request.
/// A catalog change (including a concurrent join) never fires this callback.
struct AreaJoinCompletion: Sendable {
    let verified: @MainActor @Sendable (ComponentJSON, ComponentSetupTarget) -> Void
}

extension EnvironmentValues {
    @Entry var areaJoinCompletion: AreaJoinCompletion?
}

struct AreaJoinReview: View {
    let workspace: Workspace
    let area: Area
    let client: ComponentClient
    let item: ComponentJSON
    let added: () -> Void
    let close: () -> Void

    @ViewState private var action: AreaComponentActivation?
    @ViewState private var primary: ActivationFooterAction?
    @ViewState private var dirty = false
    @ViewState private var blocked = false
    @ViewState private var discard: Bool?
    @ViewState private var visible = false
    @ViewState private var completed = false
    @ViewState private var checking = false
    @ViewState private var checkFailure: String?
    @ViewState private var access: Access?

    private struct AccessKey: Equatable {
        let epoch: UUID
        let activity: UUID
        let revision: Int
    }

    private struct Access {
        let key: AccessKey
        let services: ComponentCapabilityServices
        let pending: [ComponentJSON]?
    }

    init(workspace: Workspace, area: Area, client: ComponentClient, item: ComponentJSON,
         added: @escaping () -> Void, close: @escaping () -> Void) {
        self.workspace = workspace
        self.area = area
        self.client = client
        self.item = item
        self.added = added
        self.close = close
        _action = ViewState(initialValue: AreaComponentActivation(workspace: workspace, area: area,
                                                                  client: client, item: item))
    }

    private var key: AccessKey {
        .init(epoch: client.epoch, activity: client.activityStamp, revision: workspace.state.revision)
    }

    private var completion: AreaJoinCompletion {
        AreaJoinCompletion { receipt, target in
            guard visible, !completed, action?.verified(receipt, for: target) == true else { return }
            completed = true
            added()
        }
    }

    private func checkReceipt(_ action: AreaComponentActivation) {
        guard !checking, !client.busy, !completed else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                guard try await action.reconcile() else { throw ComponentActivationError.unknown }
                guard visible, !completed else { return }
                completed = true
                added()
            } catch { checkFailure = AreaComponentActivation.message(error) }
        }
    }

    private func leave() {
        guard !blocked, !client.busy, !completed else { return }
        if dirty { discard = true } else { close() }
    }

    var body: some View {
        let stamp = key
        let access = self.access?.key == stamp ? self.access : nil
        let candidate = action?.current
        let eligible = candidate.map { AreaComponentActivation.canAdd(client: client, item: $0) } == true
        let loading = client.revision == nil && client.message == nil
        let areaHeading = L10n.text("Area: \(area.name)")
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(action?.target.name ?? item.componentName,
                        description: action?.target.subtitle(area: areaHeading) ?? areaHeading)
                .padding(DesktopSurface.pageInset)
            Divider()
            ZStack {
                Form {
                    // Preserve drafts during a subscription refresh, but
                    // block stale actions until the current scope is known.
                    if let action, eligible || loading {
                        ComponentActivationSection(workspace: workspace, client: client, item: candidate ?? item,
                                                   target: action.target, open: nil,
                                                   services: access?.services ?? .init(), pending: access?.pending)
                    } else if let action, let candidate, client.isMember(candidate), action.journal.hasPending {
                        // The catalog can already contain the member after a
                        // timeout. Only ask for the original receipt here.
                        Text(checkFailure ?? ComponentActivationError.unknown.localizedDescription)
                            .foregroundStyle(DesktopWarning())
                        Button(L10n.text("Check result", id: "areaAddSheet.checkResult")) { checkReceipt(action) }
                            .disabled(checking)
                        if checking { ProgressView().controlSize(.small) }
                    } else {
                        Text(client.message ?? checkFailure ?? ComponentActivationError.changed.localizedDescription)
                            .foregroundStyle(DesktopWarning())
                        Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
                    }
                }
                .formStyle(.desktopSettings)
                .componentSettingsStyle()
                .disabled(loading || client.busy || completed)
                .opacity(loading ? 0 : 1)
                .accessibilityHidden(loading)
                .environment(\.componentSetupFooter, true)
                .environment(\.areaJoinCompletion, completion)
                if loading { ProgressView() }
            }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), action: leave)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("area-join-cancel")
                if eligible, let primary, primary.target == action?.target, primary.area == area.id {
                    primary.button
                }
            }
            .disabled(blocked || client.busy || completed)
            .padding(12)
        }
        .buttonStyle(.desktopFlat)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onPreferenceChange(ActivationFooterKey.self) { primary = $0 }
        .managementDraftGuard(dirty: $dirty, blocked: $blocked, pending: $discard) { _ in close() }
        .task(id: stamp) {
            guard let candidate, eligible else { return }
            let pending = try? await CenterAreaStatus.pending(client)
            guard !Task.isCancelled, key == stamp, action?.current == candidate else { return }
            self.access = Access(key: stamp, services: .init(), pending: pending)
            let services = await ComponentCapabilityServices.load(item: candidate, client: client, workspace: workspace)
            guard !Task.isCancelled, key == stamp, action?.current == candidate else { return }
            self.access = Access(key: stamp, services: services, pending: pending)
        }
        .managementSheetSize()
        .modalBackdropDismiss(disabled: blocked || client.busy || completed || discard != nil) { leave() }
    }
}

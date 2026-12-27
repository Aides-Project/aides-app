import AidesCore
import SwiftUI

/// Never keep an interactive View form, approval, offer or detail handle in a
/// service widget. Navigation opens the separately authorized View.
struct ServiceWidgetPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.dashboardWidgetSize) private var size
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var dashboardTitle
    @Environment(\.scenePhase) private var phase
    @Environment(\.projectWidgetFocus) private var projectFocus
    @ViewState private var unavailable = false
    @ViewState private var visible = false
    @ViewState private var session = ServiceWidgetSession()
    @ViewState private var reload = UUID()

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: Result<ServiceWidgetLease,ServiceWidgetLease.Blocker> {
        if let workspaceID = workspace.currentWorkspaceID,
           client.catalog?["workspaceID"] != .string(workspaceID.uuidString) { return .failure(.verification) }
        do {
            return .success(try ServiceWidgetLease(validating:client,binding:binding,online:online,
                active:phase == .active,visible:visible,device:workspace.deviceID,connection:workspace.connectionRevision))
        } catch { return .failure(error) }
    }

    private var scope: ServiceWidgetLease? { try? access.get() }

    private struct Request: Equatable {
        let lease: ServiceWidgetLease?
        let reload: UUID
    }

    private func open(_ target: String) {
        guard session.current(scope), let page = session.snapshot?.page,
              page.content["target"] == .string(target) else { return }
        if ProjectWidgetFocus.applies(binding,client:client) {
            guard let projectFocus, projectFocus.stage(binding,page:page,client:client,device:workspace.deviceID),
                  navigate(target) else {
                projectFocus?.keepOnly(nil)
                unavailable = true
                return
            }
        } else { unavailable = !navigate(target) }
    }

    private func navigation(_ snapshot: ServiceWidgetSession.Snapshot?) -> (() -> Void)? {
        guard let target = snapshot?.page.content["target"]?.stringValue,
              client.pageDestination(target, from: binding) != nil else { return nil }
        return { open(target) }
    }

    var body: some View {
        let decision = access
        let request = Request(lease:try? decision.get(),reload:reload)
        let current = session.current(request.lease)
        let snapshot = current ? session.snapshot : nil
        let deadline = session.deadline
        let face = ServiceWidgetFace(title: dashboardTitle ?? title, size: size, presentation: presentation)
        let content = model(face, decision: decision, snapshot: snapshot)
        WidgetFace(model: content, open: navigation(snapshot)) {
            ComponentSourceButton(workspace: workspace, client: client, binding: binding)
            Button { reload = UUID() } label: {
                Label(L10n.text("Reload"), systemImage: "arrow.clockwise")
                    .frame(width: 20, height: 24).contentShape(.rect)
            }
            .help(L10n.text("Reload"))
            .disabled(request.lease == nil || session.busy)
        }
        .privacySensitive()
        .onScrollVisibilityChange(threshold:0.01) { shown in
            if !shown { session.clear() }
            visible = shown
        }
        .onDisappear { session.clear() }
        .task(id:request) {
            guard !Task.isCancelled else { return }
            unavailable = false
            guard let lease = request.lease else { session.clear(); return }
            repeat {
                guard !Task.isCancelled, scope == lease else { return }
                await session.load(client,binding:binding,scope:{ scope })
                guard session.current(scope), let seconds = session.snapshot?.page.content["refresh"]?.intValue,
                      seconds > 0 else { return }
                do { try await Task.sleep(for:.seconds(min(86_400,max(60,seconds)))) } catch { return }
            } while !Task.isCancelled && session.current(scope)
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { session.expire(at:deadline) }
        }
    }

    private func model(_ face: ServiceWidgetFace,
                       decision: Result<ServiceWidgetLease, ServiceWidgetLease.Blocker>,
                       snapshot: ServiceWidgetSession.Snapshot?) -> WidgetFaceModel {
        if workspace.isConnectionBusy || workspace.hasPendingTransition {
            return face.status(.loading, ccText("Connecting…", "正在连接…"))
        }
        switch decision {
        case .failure(let blocker):
            return face.blocked(blocker)
        case .success(let lease):
            if let snapshot {
                return face.project(snapshot, kind: lease.kind, navigationFailed: unavailable)
            }
            if let failure = session.failure { return face.status(.error, failure) }
            return face.status(.loading)
        }
    }
}

/// Only the current, display-authorized snapshot reaches this projection.
/// No page actions, forms, raw provider fields or gallery samples are retained.
struct ServiceWidgetFace {
    let title: String
    let size: WidgetGridSize
    let presentation: WidgetPresentation?

    func status(_ state: WidgetFaceState, _ message: String? = nil) -> WidgetFaceModel {
        WidgetFaceModel(title: title, size: size, state: state, message: message, presentation: presentation)
    }

    func blocked(_ reason: ServiceWidgetLease.Blocker) -> WidgetFaceModel {
        let state: WidgetFaceState = switch reason {
        case .hidden: .loading
        case .offline, .account(.offline): .offline
        case .expired, .account(.expired): .expired
        case .denied, .account(.insufficientPermissions), .account(.organizationPolicy): .denied
        case .verification: .error
        case .device, .legacyRestriction, .account(.notConfigured), .account(.notApproved),
             .account(.signInRequired), .account(.paused), .account(.disconnected),
             .account(.credentialUnavailable), .account(.healthNotLinked), .account(.adminConsentRequired): .setup
        case .account: .error
        }
        return status(state, reason.message)
    }

    func project(_ snapshot: ServiceWidgetSession.Snapshot, kind: ServiceWidgetKind,
                 navigationFailed: Bool = false) -> WidgetFaceModel {
        var notices = snapshot.failures
        if kind == .botStatus {
            // The receiver's "offline" status is a local reading, not a service
            // outage. A gap or zero visible sends must never imply delivery.
            let copy = snapshot.page.copy
            if snapshot.data["status"]?.flag("gap") == true, let gap = copy.message("tile.gap") {
                notices.append(gap)
            }
            if size != .small, let scope = copy.message("tile.scope") { notices.append(scope) }
        } else {
            let issues = Set(snapshot.data.values.compactMap(ExternalServiceState.notice))
            // The session normally rejects these envelopes. Do not regress
            // to showing accompanying rows if a future reader returns one.
            if let rejection = ExternalServiceState.allCases.first(where: { $0 != .partial && issues.contains($0) }) {
                return blocked(.account(rejection))
            }
            if issues.contains(.partial) { notices.append(ExternalServiceState.partial.message) }
        }
        if navigationFailed {
            notices.insert(L10n.text("Choose a compatible view in Area Settings."), at: 0)
        }
        let message = notices.isEmpty ? nil : notices.joined(separator: "\n")
        if !snapshot.failures.isEmpty && snapshot.data.isEmpty { return status(.error, message) }
        let live = WidgetLiveProjection(page: snapshot.page, data: snapshot.data, fields: snapshot.fields)
        let content = live.model(title: title, size: size, presentation: presentation, message: message)
        // Compact cards can omit the detail line. Keep receiver health visible
        // alongside the pending count, even when a gap warning needs two lines.
        guard kind == .botStatus, size == .small,
              let first = content.rows.first, let receiver = first.detail else { return content }
        let row = WidgetFaceRow(title: first.title + " " + first.value, value: receiver)
        return WidgetFaceModel(title: title, size: size, rows: [row], message: content.message, presentation: presentation)
    }
}

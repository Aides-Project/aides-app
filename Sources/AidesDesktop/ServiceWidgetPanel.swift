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

    var body: some View {
        let decision = access
        let request = Request(lease:try? decision.get(),reload:reload)
        let current = session.current(request.lease)
        let snapshot = current ? session.snapshot : nil
        let deadline = session.deadline
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                let heading = Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                    .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                if let target = snapshot?.page.content["target"]?.stringValue,
                   client.pageDestination(target,from:binding) != nil {
                    Button { open(target) } label: {
                        HStack { heading; Image(systemName:"chevron.right").desktopUIFont(.caption).accessibilityHidden(true) }
                    }.help(L10n.text("Open view")).accessibilityHint(L10n.text("Open view"))
                } else { heading }
                if current && session.busy { ProgressView().controlSize(.small) }
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
                Button { reload = UUID() } label: {
                    Label(L10n.text("Reload"),systemImage:"arrow.clockwise")
                }.labelStyle(.iconOnly).help(L10n.text("Reload")).disabled(request.lease == nil || session.busy)
            }.buttonStyle(.plain)
            if unavailable && current {
                Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopWarning())
            }
            if workspace.isConnectionBusy || workspace.hasPendingTransition {
                ProgressView(ccText("Connecting…", "正在连接…")).controlSize(.small)
            } else if case .failure(let reason) = decision {
                if reason != .hidden {
                    Text(reason.message).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                }
            } else if let snapshot {
                if request.lease?.kind == .botStatus {
                    // The local receiver state is not a provider error. Only
                    // the heading may navigate to the independently gated View.
                    ComponentRenderer(page:snapshot.page,data:snapshot.data,state:.constant(.object([:])),
                                      perform:{ _,_ in },navigate:{ _ in },binding:binding)
                        .environment(\.componentReference,nil)
                        .environment(\.recordOffer,nil)
                } else {
                    contents(snapshot)
                }
            } else if let failure = session.failure {
                Text(failure).foregroundStyle(DesktopWarning())
            }
        }
        .privacySensitive()
        .frame(maxWidth:.infinity,alignment:.leading)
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

    @ViewBuilder private func contents(_ snapshot: ServiceWidgetSession.Snapshot) -> some View {
        let issues = Set(snapshot.data.values.compactMap(ExternalServiceState.notice))
        if !snapshot.failures.isEmpty {
            Text(snapshot.failures.joined(separator:"\n")).foregroundStyle(DesktopWarning())
        } else if issues.isEmpty && snapshot.page.primaryListEmpty(data:snapshot.data,fields:snapshot.fields) {
            Text(snapshot.page.emptyMessage ?? L10n.text("No results")).foregroundStyle(DesktopSecondary())
        }
        ForEach(ExternalServiceState.allCases.filter(issues.contains),id:\.self) { issue in
            Text(issue.message).foregroundStyle(DesktopWarning())
        }
        if snapshot.failures.isEmpty || !snapshot.data.isEmpty {
            ComponentRenderer(page:snapshot.page,data:snapshot.data,state:.constant(snapshot.fields),
                              result:nil,perform:{ _,_ in },navigate:open,binding:binding)
                .environment(\.componentReference,nil)
                .environment(\.recordOffer,nil)
        }
    }
}

import AidesCore
import SwiftUI

struct HubSpotTile: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let navigate: (String) -> Bool
    @Environment(\.hubSpotTileFocus) private var focus
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var active
    @ViewState private var visible = false
    @ViewState private var unavailable = false
    @ViewState private var session = HubSpotTileSession()

    private var online: Bool {
        workspace.isConnected && workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isConnectionBusy && !workspace.isPreview
    }

    private var access: HubSpotTileAccess? {
        guard let workspaceID = workspace.currentWorkspaceID,
              client.catalog?["workspaceID"] == .string(workspaceID.uuidString) else { return nil }
        return HubSpotTileAccess(client,widget:binding,device:workspace.deviceID,connection:workspace.connectionRevision,
                                 online:online,active:active && phase == .active,visible:visible)
    }

    private var copy: ComponentCopy {
        let item = client.installations.first { $0["id"] == binding["installation"] }
        return ComponentCopy(tables:item?["locales"]?.objectValue ?? [:],preferences:client.componentPreferences)
    }

    private func label(_ english: String, _ chinese: String) -> String {
        copy.controlLanguage == .simplifiedChinese ? chinese : english
    }

    private func open(_ grant: HubSpotTileAccess) {
        guard grant == access, let focus, focus.stage(grant,client:client,widget:binding), navigate("hubspot") else {
            focus?.keepOnly(nil)
            unavailable = true
            return
        }
        session.clear()
    }

    var body: some View {
        let grant = access
        let deadline = session.deadline
        VStack(alignment:.leading,spacing:10) {
            HStack(alignment:.firstTextBaseline) {
                Text(verbatim:title).desktopUIFont(.title3,weight:.semibold)
                    .frame(maxWidth:.infinity,alignment:.leading)
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if !online {
                Text(ExternalServiceState.offline.message).foregroundStyle(DesktopSecondary())
            } else if let grant {
                Text(verbatim:label("Portal #","门户 #") + grant.portal)
                    .monospacedDigit().desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                if let receipt = session.current(grant) {
                    projection(receipt)
                } else if session.busy {
                    ProgressView().controlSize(.small)
                } else if let failure = session.failure {
                    Text(verbatim:failure).foregroundStyle(DesktopWarning())
                    Text(label("Open the portal to check due tasks.", "请打开此门户核对到期任务。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                } else {
                    Text(label("Refresh the due count in the HubSpot view.", "请在 HubSpot 页面刷新到期任务数。"))
                        .foregroundStyle(DesktopSecondary())
                }
                Button(label("Open HubSpot view", "打开 HubSpot 页面")) { open(grant) }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("hubspot-tile-open")
                    .accessibilityHint(label("Review tasks in this portal.", "在此门户中核对任务。"))
                if unavailable {
                    Text(L10n.text("Choose a compatible view in Area Settings.")).foregroundStyle(DesktopSecondary())
                }
            } else if visible && active && phase == .active {
                Text(label("Sign in and check task access, the portal and its view in Area Settings.",
                           "请登录并在领域设置中检查任务权限、门户及对应视图。")).foregroundStyle(DesktopSecondary())
            }
        }
        .privacySensitive()
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onScrollVisibilityChange(threshold:0.01) { shown in
            visible = shown
            if !shown { session.clear() }
        }
        .onDisappear { visible = false; session.clear() }
        .task(id:grant) {
            guard !Task.isCancelled, grant == access else { return }
            unavailable = false
            guard grant != nil else { session.clear(); return }
            await session.load(client,widget:binding,access:{ access })
        }
        .task(id:deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
            if !Task.isCancelled { session.expire(at:deadline) }
        }
    }

    private var login: String {
        copy.message("tile.empty") ?? label("Sign in if needed and refresh tasks due in HubSpot.",
                                           "请按需登录并在 HubSpot 刷新到期任务数。")
    }

    @ViewBuilder private func projection(_ receipt: HubSpotTileReceipt) -> some View {
        switch receipt.value {
        case let .count(count,partial):
            let time = receipt.asOf.formatted(.dateTime.locale(L10n.locale).month().day().hour().minute().second())
            VStack(alignment:.leading,spacing:4) {
                Text(verbatim:partial ? label("At least \(count) due","至少 \(count) 项到期") :
                                        label("\(count) due","\(count) 项到期"))
                    .desktopUIFont(.title2,weight:.semibold).monospacedDigit()
                if partial {
                    Text(ExternalServiceState.partial.message).foregroundStyle(DesktopWarning())
                }
                let until = receipt.deadline.formatted(.dateTime.locale(L10n.locale).hour().minute().second())
                NativeReportLine {
                    Text(label("Updated \(time)", "更新于 \(time)"))
                    Text(label("Hidden at \(until)", "将于 \(until) 隐藏"))
                }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            .accessibilityElement(children:.combine)
        case .unknown:
            Text(label("Count unknown. Check task access and refresh in HubSpot.",
                       "数量未知。请检查任务读取权限并在 HubSpot 刷新。")).foregroundStyle(DesktopWarning())
        case .login:
            Text(verbatim:login).foregroundStyle(DesktopSecondary())
        }
    }
}

import AidesCore
import SwiftUI

extension ComponentClient.PauseChange {
    @MainActor
    func impact(in client: ComponentClient, host: String) -> String {
        let grants = client.bindings.filter { $0.text("installation") == package.fieldID }
        let configured = grants.filter { $0["configuredEnabled"]?.boolValue ?? $0.flag("enabled") }
        let names = Set(configured.map { client.entryTitle($0) }.filter { !$0.isEmpty }).sorted()
        let ids = Set(grants.map(\.fieldID))
        let rules = client.rules.filter { ids.contains($0.text("binding")) && AreaRulePolicy.configured($0) }
        var lines = [ccText("Workspace host: \(host)", "工作区主机：\(host)")]
        if client.installations.contains(where: { $0.fieldID != package.fieldID && $0.componentName == package.componentName }) {
            lines.append(package.sourceLabel)
            lines.append(package.fieldID)
        }
        if !names.isEmpty {
            let preview = Array(names.prefix(4)).formatted(.list(type: .and).locale(L10n.locale))
            let more = names.count > 4 ? ccText(" and \(names.count - 4) more", "等 \(names.count) 项") : ""
            lines.append(ccText("Selected features and sources: ", "已选择的功能和来源：") + preview + more)
        }
        if resume {
            lines.append(ccText(
                "Only selected features with valid access can run again. Disabled features stay off. No new access is granted.",
                "仅恢复已选择且授权仍有效的功能。手动关闭的功能保持关闭，不新增权限。"))
        } else {
            lines.append(ccText(
                "This stops new calls in this Area and its projects on every device. Settings and saved data stay here. Other Areas are unaffected.",
                "所有设备将停止在此领域和下属项目中发起新调用。保留设置和已保存的数据，其他领域不受影响。"))
            lines.append(ccText(
                "Open pages, pending approvals and temporary private replies expire. Actions already sent cannot be recalled. Check any unknown results before trying again.",
                "已打开的页面、待审批请求和临时私密回复将失效。已发出的操作无法撤回，结果不明时请先核对。"))
            if package["manifest"]?.fieldID == "mastodon",
               configured.contains(where: { $0.text("kind") == "view" && $0.text("entry") == "mastodon" }) {
                lines.append(ccText("Linked local Mastodon drafts will be cleared.", "关联的本地 Mastodon 草稿将被清除。"))
            }
        }
        if !rules.isEmpty {
            lines.append(resume
                ? ccText("Enabled automations (\(rules.count)) can run at their next trigger. Missed runs won’t be replayed.",
                         "\(rules.count) 条已开启的自动化可从下次触发起运行，不补跑。")
                : ccText("Enabled automations (\(rules.count)) pause and queued runs are cleared.",
                         "\(rules.count) 条已开启的自动化将暂停，排队中的任务将清除。"))
        }
        return lines.joined(separator: "\n\n")
    }
}

/// This action belongs only in the joined component’s own management context.
/// A confirmed pause can retire approvals, so it has an explicit review step.
struct ComponentPauseControl: View {
    let client: ComponentClient
    let package: ComponentJSON
    let workspace: Workspace
    @ViewState private var review: Review?
    @ViewState private var performing = false
    @ViewState private var failure: (epoch: UUID, message: String)?

    private struct Review {
        let change: ComponentClient.PauseChange
        let host: ComponentUpdateHost
        let areaName: String
        let title: String
        let message: String
    }

    private var host: ComponentUpdateHost? { ComponentUpdateHost.current(workspace) }
    private var areaName: String? { workspace.state.areas.first { $0.id == client.area }?.name }
    private var paused: Bool { client.isPaused(package) }

    var body: some View {
        if client.project == nil, client.isMember(package) {
            VStack(alignment: .leading, spacing: 6) {
                if !client.supportsComponentPause {
                    hint(ccText("To pause just this component, update Aides on the workspace host (\(workspace.componentHostName)).",
                                "要单独暂停此组件，请在工作区主机（\(workspace.componentHostName)）上更新 Aides。"))
                    Link(ccText("Aides releases", "查看 Aides 版本"), destination: AidesSite.repository.appending(path: "releases/latest"))
                        .desktopLink()
                } else if client.areaEnabled {
                    if let problem {
                        Text(verbatim: problem).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L10n.text("Reload")) {
                            performing = true
                            Task {
                                defer { performing = false }
                                await client.refresh(force: true)
                                failure = nil
                            }
                        }.buttonStyle(.desktopFlat).disabled(performing || client.busy)
                    } else {
                        Button(paused ? ccText("Resume in this Area…", "在此领域恢复…") :
                                   ccText("Pause in this Area…", "在此领域暂停…"), action: prepare)
                            .buttonStyle(.desktopFlat)
                            .disabled(performing || client.busy)
                            .accessibilityIdentifier("component-pause-" + package.fieldID)
                            .accessibilityLabel(paused
                                ? ccText("Resume \(package.componentName) in \(areaName ?? "")", "在「\(areaName ?? "")」恢复「\(package.componentName)」")
                                : ccText("Pause \(package.componentName) in \(areaName ?? "")", "在「\(areaName ?? "")」暂停「\(package.componentName)」"))
                        if performing {
                            ProgressView().controlSize(.small)
                        } else if paused {
                            hint(ccText("Your choices are saved. Resuming uses only access that’s still valid.",
                                        "已保留你的选择。恢复时只使用仍有效的授权。"))
                        }
                    }
                } else if paused {
                    hint(ccText("This component will stay paused when you turn Area components back on.",
                                "重新开启领域组件后，此组件仍会保持暂停。"))
                }
            }
            .preference(key: SettingsBusyKey.self, value: review != nil || performing)
            .onChange(of: host) { review = nil; failure = nil }
            .onChange(of: client.epoch) { review = nil }
            .onChange(of: package["generation"]) { review = nil; failure = nil }
            .alert(review?.title ?? "Aides", isPresented: Binding(
                get: { review != nil }, set: { if !$0 { review = nil } }), presenting: review) { target in
                Button(target.change.resume ? L10n.text("Resume") : L10n.text("Pause")) { submit(target) }
                Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            } message: { Text(verbatim: $0.message) }
        }
    }

    private var problem: String? {
        if let failure, failure.epoch == client.epoch { return failure.message }
        guard !client.busy, !performing else { return nil }
        guard let host, let change = client.pauseChange(for: package),
              host.workspace == nil || host.workspace?.uuidString == change.workspace.stringValue else {
            return ccText("Couldn’t verify the component’s pause status. Reload to check.",
                          "无法核实此组件的暂停状态，请重新加载。")
        }
        return nil
    }

    private func hint(_ value: String) -> some View {
        Text(verbatim: value).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
    }

    private func prepare() {
        guard !performing, review == nil, let host, let areaName,
              let change = client.pauseChange(for: package),
              host.workspace == nil || host.workspace?.uuidString == change.workspace.stringValue else {
            failure = (client.epoch, L10n.text("Reload before saving."))
            return
        }
        let title = change.resume
            ? ccText("Resume “\(package.componentName)” in “\(areaName)”?", "在「\(areaName)」恢复「\(package.componentName)」？")
            : ccText("Pause “\(package.componentName)” in “\(areaName)”?", "在「\(areaName)」暂停「\(package.componentName)」？")
        review = Review(change: change, host: host, areaName: areaName, title: title,
                        message: change.impact(in: client, host: workspace.componentHostName))
    }

    private func submit(_ target: Review) {
        guard !performing else { return }
        performing = true
        Task {
            defer { performing = false }
            guard host == target.host, areaName == target.areaName else { return }
            do {
                try await client.applyPauseChange(target.change)
            } catch {
                guard host == target.host, client.catalog?["workspaceID"] == target.change.workspace,
                      CenterAreaStatus.current(target.change.package, in: client) != nil else { return }
                failure = (client.epoch, ccText("Couldn’t confirm this change. Reload to check before trying again.",
                                                "无法确认本次更改，请重新加载核对后再试。"))
            }
        }
    }
}

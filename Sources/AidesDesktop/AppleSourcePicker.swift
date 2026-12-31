import AidesCore
import AppKit
import SwiftUI

struct AppleSourceTicket: Equatable {
    let id: String
    let target: UUID
    let scope: ComponentJSON
    let workspace: String
    let label: String

    func matches(_ value: ComponentJSON, device: UUID?) -> Bool {
        device == target && AppleSourceScope.project(value) == scope
    }
}

extension BindingDraft {
    func appleActions(_ connector: ComponentJSON?) -> [String] {
        let selected = Set(value.strings("operations"))
        return AppleSourceScope.operations(connector).map(\.fieldID).filter(selected.contains)
    }

    func canSaveAppleSource(_ connector: ComponentJSON?) -> Bool {
        if !value.flag("enabled") || appleActions(connector).isEmpty { return true }
        return appleTicket?.matches(value, device: appleTarget) == true
    }

    mutating func revokeAppleSource(_ connector: ComponentJSON?) {
        let removed = Set(appleActions(connector))
        value = value.updating("operations", .array(value.items("operations").filter { !removed.contains($0.stringValue ?? "") }))
            .updating("resources", .array(value.items("resources").filter { $0 != .string("apple") }))
            .updating("appleCloud", nil)
        appleTarget = nil
        appleTicket = nil
    }

    func appleSubmission(_ binding: ComponentJSON, connector: ComponentJSON?) -> ComponentJSON {
        let needsTicket = value.flag("enabled") && !appleActions(connector).isEmpty
        return binding.updating("apple", nil).updating("appleTicket", needsTicket ? appleTicket.map { .string($0.id) } : nil)
    }
}

extension ComponentClient {
    func cancelAppleSelection(_ id: String, workspace: String) {
        Task { _ = try? await request("appleCancel", ["workspaceID": .string(workspace), "ticket": .string(id)]) }
    }
}

enum AppleSourceAvailability {
    static func problem(_ status: AppleDeviceStatus?, profile: String, actions: [String], local: Bool) -> AppleFailure? {
        guard let status else { return .offline }
        switch status.capabilities.session {
        case .locked: return .locked
        case .headless: return .headless
        case .interactive: break
        }
        guard let service = status.capabilities.services.first(where: { $0.profile == profile }),
              service.access != .unavailable,
              !local || actions.allSatisfy({ ApplePrivacy.permits(profile: profile, operation: $0) })
        else { return .unavailable }
        if service.access == .denied || service.access == .restricted { return .unauthorized }
        if profile == WeatherSession.profile, service.access != .unknown && service.access != .authorized {
            return .unavailable
        }
        if !Set(actions).isSubset(of: service.operations) { return .unsupported }
        return nil
    }

    static func message(_ issue: AppleFailure) -> String {
        switch issue {
        case .offline: L10n.text("The selected Mac is offline. Open Aides there and refresh.")
        case .locked: L10n.text("Unlock the selected Mac and refresh.")
        case .headless: L10n.text("Sign in to the selected Mac and open Aides.")
        case .unauthorized: L10n.text("Check Aides permissions in System Settings → Privacy & Security on the selected Mac, then refresh.")
        case .unavailable: L10n.text("The service is unavailable on this Mac. Check the app and macOS versions.")
        case .unsupported: L10n.text("These operations are unavailable on this Mac. Change the selection or choose another Mac.")
        case .timeout: L10n.text("Selection timed out. Choose the source again.")
        case .busy: L10n.text("The selected Mac is busy. Try again shortly.")
        case .cancelled: L10n.text("The selection was declined or cancelled. No access was granted.")
        case .revoked, .conflict: L10n.text("The selection expired or changed. Review the resource and choose again.")
        default: L10n.text("Selection failed. Check access on the chosen Mac and try again.")
        }
    }

    static func message(_ issue: AppleFailure, profile: String, selecting: Bool) -> String {
        if profile == "apple.music", let text = AppleMusicSetup.message(issue, selecting: selecting) { return text }
        if profile == WeatherSession.profile, let text = WeatherSetup.message(issue) { return text }
        return message(issue)
    }

    static func status(_ access: AppleAccess) -> String {
        switch access {
        case .notDetermined: L10n.text("Access has not been requested.")
        case .limited: L10n.text("Access is limited to the selected items.")
        case .writeOnly: L10n.text("Write-only access. Browsing or editing needs full access.")
        case .authorized: L10n.text("System permission is available.")
        case .restricted: L10n.text("Access is restricted by system policy on the selected Mac.")
        case .denied: message(.unauthorized)
        case .unavailable: message(.unavailable)
        case .unknown: L10n.text("The Mac will check access when you choose a source.")
        }
    }
}

struct AppleSourcePicker: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let installation: ComponentJSON
    let connector: ComponentJSON
    let profile: String
    @Binding var draft: BindingDraft
    var discoverDevices: @MainActor (Workspace, UUID) async throws -> [AppleDeviceStatus] = { workspace, id in
        guard workspace.currentWorkspaceID == id else { throw CancellationError() }
        return try await workspace.authenticated().post(["apple-devices"], body: AppleDiscovery(workspace: id))
    }

    @ViewState private var devices: [AppleDeviceStatus]?
    @ViewState private var retry = UUID()
    @ViewState private var refreshing = false
    @ViewState private var failure: String?
    @ViewState private var pending: Request?
    @ViewState private var token: String?

    private struct Request: Equatable {
        let id = UUID()
        let session: ChatSession
        let target: UUID
        let workspace: String
        let scope: ComponentJSON
    }

    private var actions: [String] { draft.appleActions(connector) }
    private var scope: ComponentJSON { AppleSourceScope.project(draft.value) }
    private var workspaceID: String { client.catalog?.text("workspaceID") ?? "" }
    private var status: AppleDeviceStatus? { devices?.first { $0.device == draft.appleTarget } }
    private var service: AppleServiceStatus? { status?.capabilities.services.first { $0.profile == profile } }
    private var local: Bool { draft.appleTarget != nil && draft.appleTarget == workspace.deviceID }
    private var problem: AppleFailure? {
        if let target = draft.appleTarget, !workspace.state.devices.contains(where: { $0.id == target }) { return .revoked }
        return AppleSourceAvailability.problem(status, profile: profile, actions: actions, local: local)
    }
    private var targets: [UUID] {
        var ids = workspace.state.devices.map(\.id)
        if let saved = draft.appleTarget, !ids.contains(saved) { ids.append(saved) }
        return ids
    }
    private var agent: Bool {
        AppleSourceScope.operations(connector).contains { actions.contains($0.fieldID) && $0.strings("availability").contains("agent") }
    }

    var body: some View {
        Section {
            overview
            if let source = draft.value["apple"] {
                savedSource(source)
            }
            if draft.value.flag("enabled") {
                if actions.isEmpty {
                    Text(L10n.text("Select operations before choosing a source.")).desktopUIFont(.callout)
                } else {
                    selection
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Source"))
        }
        .task(id: retry) { await discover() }
        .preference(key: SettingsBusyKey.self, value: pending != nil)
        .task(id: pending) { if let pending { await select(pending) } }
        .task(id: draft.appleTicket?.id) {
            guard let selected = draft.appleTicket else { return }
            do { try await Task.sleep(for: .seconds(100)) } catch { return }
            if selected == draft.appleTicket {
                draft.appleTicket = nil
                failure = AppleSourceAvailability.message(.timeout)
            }
        }
        .onChange(of: scope) { _, _ in
            reset()
            if !draft.value.flag("eligible") || !agent { draft.value = draft.value.updating("appleCloud", nil) }
        }
        .onChange(of: draft.appleTarget) { _, _ in
            draft.value = draft.value.updating("appleCloud", nil)
            reset()
        }
        .onChange(of: ChatSession(workspace)) { _, _ in reset(); retry = UUID() }
        .onDisappear { cancelPending() }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(AppleSourceCopy.title(profile), systemImage: "desktopcomputer")
                .accessibilityLabel(L10n.text("System service") + ", " + AppleSourceCopy.title(profile))
            if profile == "apple.music" {
                Text(verbatim: AppleMusicSetup.requirements)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            } else if profile == WeatherSession.profile {
                Text(verbatim: WeatherSetup.requirements)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func savedSource(_ source: ComponentJSON) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let target = UUID(uuidString: source.text("device"))
            let name = workspace.state.devices.contains(where: { $0.id == target }) ?
                workspace.deviceLabel(target) : L10n.text("Device no longer paired")
            ReviewField(title: L10n.text("Saved source"), value: source.text("label") + "\n" + name)
            if actions.isEmpty || !draft.value.flag("enabled") {
                Text(L10n.text("The source will be detached when you save. Choose it again to restore access."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else {
                Text(L10n.text("Applies only to this binding. Saving revokes its current source without changing macOS permissions."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Button(L10n.text("Revoke source access"), role: .destructive) {
                    draft.revokeAppleSource(connector)
                }.buttonStyle(.desktopFlat).disabled(pending != nil)
            }
        }
    }

    @ViewBuilder private var selection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Select a Mac for this service. System permissions are managed on that Mac."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DesktopPicker(L10n.text("Execution Mac"), selection: $draft.appleTarget,
                          options: [.init(UUID?.none, L10n.text("Choose a Mac"))] + targets.map {
                              DesktopOption(Optional($0), workspace.deviceLabel($0), systemImage: workspace.deviceSymbol($0))
                          })
                .accessibilityIdentifier("apple-source-device")
                .disabled(pending != nil)
                .help(draft.appleTarget.map { workspace.deviceLabel($0) } ?? L10n.text("Choose a Mac"))
        }
        if draft.value.flag("eligible") && agent {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Choose cloud model access separately for each source."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Toggle(L10n.text("Allow this source for cloud model approval"), isOn: Binding(
                    get: { draft.value.flag("appleCloud") },
                    set: { draft.value = draft.value.updating("appleCloud", .bool($0)) }
                )).toggleStyle(.switch)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Button(L10n.text("Refresh devices")) { retry = UUID() }
                .buttonStyle(.desktopFlat).disabled(refreshing || pending != nil)
            if refreshing { ProgressView().controlSize(.small) }
            if let target = draft.appleTarget, devices != nil, !refreshing {
                details
                if pending != nil {
                    ProgressView(L10n.text("Complete the selection on the chosen Mac, then return here to review and save."))
                        .controlSize(.small)
                    Button(L10n.text("Cancel selection")) { cancelPending() }.buttonStyle(.desktopFlat)
                } else {
                    if let choice = draft.appleTicket {
                        ReviewField(title: L10n.text("Selected source"), value: choice.label + "\n" + workspace.deviceLabel(choice.target))
                    } else if problem == nil {
                        Text(L10n.text("Choose a source before saving. This binding is tied to the selected Mac."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    Button(L10n.text("Choose source…")) {
                        guard let session = ChatSession(workspace), problem == nil else { return }
                        reset()
                        pending = Request(session: session, target: target, workspace: workspaceID, scope: scope)
                    }.buttonStyle(.desktopFlatProminent)
                        .disabled(problem != nil || client.busy || client.revision != revision)
                        .accessibilityIdentifier("apple-source-select")
                }
            }
            if let failure { Text(failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
        }
    }

    @ViewBuilder private var details: some View {
        if let problem {
            Text(issueText(problem)).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                .fixedSize(horizontal: false, vertical: true)
            if problem == .unsupported, let service {
                let blocked = actions.filter { !service.operations.contains($0) }.map(AppleSourceCopy.operation)
                Text(verbatim: blocked.joined(separator: "\n")).desktopUIFont(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if local && problem == .unauthorized && service?.access != .restricted && profile != WeatherSession.profile {
                Button(L10n.text("Open System Settings…")) {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    }
                }.buttonStyle(.desktopFlat)
            }
        } else if let service, let status {
            let access = profile == WeatherSession.profile ? WeatherSetup.candidate : AppleSourceAvailability.status(service.access)
            Text(verbatim: access).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DisclosureGroup(ccText("System and service versions", "系统与服务版本")) {
                Text(verbatim: [status.capabilities.os, service.version].compactMap { $0 }.joined(separator: "\n"))
                    .desktopUIFont(.callout).textSelection(.enabled)
            }
        }
    }

    private func issueText(_ problem: AppleFailure) -> String {
        if problem == .revoked { return L10n.text("Device no longer paired") }
        if service?.access == .restricted { return AppleSourceAvailability.status(.restricted) }
        return AppleSourceAvailability.message(problem, profile: profile, selecting: false)
    }

    private func discover() async {
        let identity = retry
        refreshing = true
        devices = nil
        failure = nil
        defer { if retry == identity { refreshing = false } }
        guard let session = ChatSession(workspace), let workspaceUUID = UUID(uuidString: workspaceID) else {
            failure = L10n.text("Connection interrupted. Reconnect to the same workspace and retry.")
            return
        }
        do {
            let list = try await discoverDevices(workspace, workspaceUUID)
            guard !Task.isCancelled, session == ChatSession(workspace), identity == retry else { return }
            devices = list
        } catch {
            if !Task.isCancelled, identity == retry, session == ChatSession(workspace) {
                failure = ccText("Couldn’t check device status. Check the workspace connection and refresh devices.",
                                 "未能核实设备状态。请检查工作区连接，再刷新设备。")
            }
        }
    }

    private func select(_ request: Request) async {
        do {
            guard let generation = installation["generation"], request.session == ChatSession(workspace),
                  request.scope == scope, request.target == draft.appleTarget else { throw AppleFailure.revoked }
            // Retain the start response even if the user immediately dismisses the
            // sheet. The ticket is then explicitly cancelled without polling.
            let response = try await Task {
                try await client.request("appleSelect", [
                    "workspaceID": .string(request.workspace), "target": .string(request.target.uuidString),
                    "revision": .number(Double(revision)), "generation": generation, "scope": request.scope,
                    "hostCapabilities": HostCapability.advertisement
                ])
            }.value
            let id = response.text("ticket")
            guard UUID(uuidString: id) != nil, response.text("target") == request.target.uuidString else { throw AppleFailure.invalid }
            guard !Task.isCancelled, pending == request else {
                client.cancelAppleSelection(id, workspace: request.workspace)
                return
            }
            token = id
            while true {
                try await Task.sleep(for: .milliseconds(700))
                let ready = try await client.request("applePoll", ["ticket": .string(id), "workspaceID": .string(request.workspace)])
                guard pending == request, scope == request.scope, draft.appleTarget == request.target,
                      request.session == ChatSession(workspace), ready.text("ticket") == id,
                      ready.text("target") == request.target.uuidString else { throw AppleFailure.revoked }
                if let reason = AppleFailure(rawValue: ready.text("failure")) { throw reason }
                if let label = ready["label"]?.stringValue {
                    draft.appleTicket = AppleSourceTicket(id: id, target: request.target, scope: scope,
                                                          workspace: request.workspace, label: label)
                    token = nil
                    pending = nil
                    retry = UUID()
                    return
                }
            }
        } catch {
            guard pending == request else { return }
            cancelPending()
            switch error {
            case let issue as AppleFailure: failure = AppleSourceAvailability.message(issue, profile: profile, selecting: true)
            case ServerError.response(409, _): failure = AppleSourceAvailability.message(.conflict)
            case ServerError.response(429, _): failure = AppleSourceAvailability.message(.busy)
            case is URLError, is CancellationError: failure = ResourceNotice.message(error)
            default: failure = AppleSourceAvailability.message(.invalid)
            }
        }
    }

    private func reset() {
        cancelPending()
        draft.appleTicket = nil
        failure = nil
    }

    private func cancelPending() {
        if let token, let pending { client.cancelAppleSelection(token, workspace: pending.workspace) }
        token = nil
        pending = nil
    }
}

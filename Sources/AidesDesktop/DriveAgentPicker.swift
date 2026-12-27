import AidesCore
import AppKit
import SwiftUI

/// This action belongs to the Google Agent project, never to a selected
/// connection. It cannot produce a binding, a file reference or a login.
struct DriveAgentPickerScope: Equatable {
    let workspace: ComponentJSON
    let area: UUID
    let installation: String
    let revision: Int
    let epoch: UUID

    @MainActor
    init?(client: ComponentClient, installation: String, revision: Int) {
        guard let workspace = client.catalog?["workspaceID"], UUID(uuidString:workspace.stringValue ?? "") != nil,
              UUID(uuidString:installation) != nil, let area = client.area else { return nil }
        self.workspace = workspace
        self.area = area
        self.installation = installation
        self.revision = revision
        epoch = client.epoch
        guard current(client) else { return nil }
    }

    var fields: ComponentClient.Payload {
        ["workspaceID":workspace,"area":.string(area.uuidString),"installation":.string(installation),
         "revision":.number(Double(revision)),"hostCapabilities":HostCapability.advertisement]
    }

    @MainActor
    func current(_ client: ComponentClient) -> Bool {
        let agent = GoogleDrivePurpose.agent
        return client.epoch == epoch && client.revision == revision && client.catalog?["workspaceID"] == workspace &&
            client.area == area && client.areaEnabled && client.project == nil && client.members.contains {
                $0.fieldID == installation && $0["connectors"]?[agent.rawValue]?["connections"] ==
                    .array([.object(["id":.string(agent.rawValue),"origin":.string(agent.origin)])])
            }
    }

    static func registration(_ access: ComponentAccountAccess) -> String? {
        let agent = GoogleDrivePurpose.agent
        let choice = ComponentJSON.object(["id":.string(agent.rawValue),"origin":.string(agent.origin)])
        guard let profile = access.profile(entry:agent.rawValue,choice:choice,standard:false),
              profile.flag("pickerEnabled"), let client = profile["pickerClientID"]?.stringValue,
              client.wholeMatch(of:/[1-9][0-9]*-[a-z0-9]+\.apps\.googleusercontent\.com/) != nil else { return nil }
        return client
    }

    @MainActor
    func submit(client: ComponentClient, registration: String, session: ComponentOAuthSession,
                open: (URL) -> Bool) async throws -> Bool {
        func check() throws {
            try Task.checkCancellation()
            try session.check()
            guard current(client) else { throw CancellationError() }
        }
        try check()
        let listener = try await OAuthLoopbackReceiver(.googleDriveAgentPicker,timeout:.seconds(300))
        defer { listener.close() }
        var input = fields
        input["port"] = .number(Double(listener.port))
        let start = try await Task {
            try session.check()
            return try await session.begin(input)
        }.value
        guard let flow = start["flow"], UUID(uuidString:flow.stringValue ?? "") != nil else { throw ServerError.invalidResponse }
        do {
            try check()
            guard let url = URL(string:start.text("authorization"),encodingInvalidCharacters:false),
                  let items = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                  items.first(where:{ $0.name == "client_id" })?.value == registration
            else { throw ServerError.invalidResponse }
            try listener.arm(authorizationURL:url)
            guard open(url) else { throw ComponentAccountAccess.Failure.browser }
            let response = try await listener.receive()
            listener.close()
            try check()
            var payload = fields
            payload["flow"] = flow
            payload["response"] = .string(response.rawTarget)
            let result = try await client.request("googleDriveAgentPickerFinish",payload)
            try check()
            if response.denied, result == .object(["denied":.bool(true)]) { return false }
            guard !response.denied, result == .object(["submitted":.bool(true)]) else { throw ServerError.invalidResponse }
            return true
        } catch {
            listener.close()
            await Task { await session.cancel(flow) }.value
            throw error
        }
    }
}

struct DriveAgentPicker: View {
    let workspace: Workspace
    let client: ComponentClient
    let scope: DriveAgentPickerScope
    @ViewState private var registration: String?
    @ViewState private var message: String?
    @ViewState private var action: Action? = .discover

    private enum Action: Equatable { case discover, submit }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            DesktopSectionHeader(L10n.text("Google Drive Agent file access"))
            if registration != nil {
                Text(L10n.text("Check the account in your browser. Google grants drive.file to the Agent app for one file, including possible edits. Aides only supports approved reads. This grant is separate from the account above and from Files."))
                    .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                if action == .submit {
                    SettingsActions {
                        ProgressView(L10n.text("Choose one file in your browser.")).controlSize(.small)
                        Button(L10n.text("Cancel")) { action = nil; message = L10n.text("Check your Google permissions before trying again.") }
                    }
                } else {
                    Button(L10n.text("Choose a file for Google Drive Agent…")) {
                        guard action == nil, scope.current(client) else { return }
                        action = .submit
                    }
                        .accessibilityIdentifier("googleDriveAgentPicker")
                }
                Text(L10n.text("If you chose the wrong account, revoke the Agent app in your Google Account. Other Agent connections for that account may need to sign in again."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            } else if action == .discover {
                ProgressView().controlSize(.small)
            } else if scope.current(client) {
                Button(L10n.text("Retry")) { action = .discover }
            }
            if let message {
                Text(message).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
        }
        .buttonStyle(.desktopFlat)
        .preference(key: SettingsBusyKey.self, value: action == .submit)
        .onAppear { if registration == nil && action == nil { action = .discover } }
        .onChange(of: scope.current(client), initial: true) { _, live in
            if !live { registration = nil; message = nil; action = nil }
        }
        .onChange(of: scope) { registration = nil; message = nil; action = .discover }
        .onDisappear { registration = nil; message = nil; action = nil }
        .task(id:action) {
            guard let action else { return }
            await perform(action)
        }
    }

    static func unavailable(_ info: ComponentAccountAccess) -> String {
        let agent = GoogleDrivePurpose.agent
        let choice = ComponentJSON.object(["id":.string(agent.rawValue),"origin":.string(agent.origin)])
        guard let profile = info.profile(entry:agent.rawValue,choice:choice,standard:false) else {
            return agent.unavailable(info.availability)
        }
        if profile.flag("pickerEnabled") && profile["pickerClientID"] == nil {
            return ComponentAccountAccess.Failure.message(ComponentAccountAccess.Failure.upgrade,browser:true)
        }
        return L10n.text("The host has no approved Google Picker configuration for Drive Agent.")
    }

    private func perform(_ request: Action) async {
        defer { if !Task.isCancelled && request == action { action = nil } }
        message = nil
        do {
            guard scope.current(client) else { throw CancellationError() }
            switch request {
            case .discover:
                let info = try await ComponentAccountAccess.discover(client:client,installation:scope.installation,
                    entry:GoogleDrivePurpose.agent.rawValue,workspace:scope.workspace,local:workspace.isLocalMode,standard:false)
                try Task.checkCancellation()
                guard scope.current(client), action == request else { return }
                registration = DriveAgentPickerScope.registration(info)
                if registration == nil {
                    message = Self.unavailable(info)
                }
            case .submit:
                guard let registration else { return }
                let session = try ComponentOAuthSession.capture(workspace,id:scope.workspace,agentPicker:scope)
                let submitted = try await scope.submit(client:client,registration:registration,session:session,
                    open:{ NSWorkspace.shared.open($0) })
                try Task.checkCancellation()
                guard scope.current(client), action == request else { return }
                message = submitted
                    ? L10n.text("Google processed the request. Aides could not verify the browser account. In a private task, choose the matching Agent connection and approve a search to check file eligibility.")
                    : L10n.text("Google file selection was cancelled.")
            }
        } catch {
            guard !Task.isCancelled, action == request, scope.current(client) else { return }
            registration = nil
            message = request == .discover
                ? ComponentAccountAccess.Failure.message(error,browser:true)
                : L10n.text("Could not confirm the request. Check your Google permissions and reopen the binding before trying again.")
        }
    }
}

import AidesCore
import Foundation

/// The authenticated request lease may disappear while the browser is open.
/// Only cancellation can outlive it, and only for a flow on the original host.
@MainActor
struct ComponentOAuthSession {
    let current: () -> Bool
    let begin: (ComponentClient.Payload) async throws -> ComponentJSON
    let cancel: (ComponentJSON) async -> Void

    func check() throws {
        guard current() else { throw CancellationError() }
    }

    static func capture(_ workspace: Workspace, id: ComponentJSON, picker: GoogleDriveChoiceScope? = nil,
                        agentPicker: DriveAgentPickerScope? = nil, officePicker: EcosystemPickerScope? = nil,
                        nextcloudRevision: Int? = nil) throws -> Self {
        guard [picker != nil,agentPicker != nil,officePicker != nil,nextcloudRevision != nil].filter({ $0 }).count <= 1 else { throw CancellationError() }
        guard let channel = workspace.componentAccountChannel, let device = workspace.deviceID,
              let expected = UUID(uuidString:id.stringValue ?? ""),
              workspace.currentWorkspaceID == expected || (channel == .local && workspace.currentWorkspaceID == nil)
        else { throw CancellationError() }
        let client = try workspace.authenticated()
        let reset = workspace.workspaceResetRevision
        let route = ["components","manage"]
        return Self(current:{
            guard workspace.workspaceResetRevision == reset, workspace.componentAccountChannel == channel,
                  workspace.deviceID == device, let active = try? workspace.authenticated(),
                  active.endpoint.url == client.endpoint.url, active.requests === client.requests,
                  active.credential?.token == client.credential?.token else { return false }
            return workspace.currentWorkspaceID == expected || (channel == .local && workspace.currentWorkspaceID == nil)
        },begin:{ input in
            // Keep this authenticated receipt even if the workspace changed
            // during the request. The caller will only use it to cancel.
            guard input["workspaceID"] == id else { throw CancellationError() }
            var payload = input
            if let nextcloudRevision {
                guard input["revision"]?.intValue == nextcloudRevision else { throw CancellationError() }
                payload["action"] = .string("nextcloudBegin")
            } else if let officePicker {
                guard officePicker.workspace == id, input.filter({ $0.key != "port" }) == officePicker.fields
                else { throw CancellationError() }
                payload["action"] = .string("ecosystemPickerStart")
            } else if let picker {
                guard picker.workspace == id, input.filter({ $0.key != "port" }) == picker.fields else { throw CancellationError() }
                payload["action"] = .string("googleDrivePickerStart")
            } else if let agentPicker {
                guard agentPicker.workspace == id, input.filter({ $0.key != "port" }) == agentPicker.fields
                else { throw CancellationError() }
                payload["action"] = .string("googleDriveAgentPickerStart")
            } else {
                payload["action"] = .string("oauthBegin")
            }
            payload["hostCapabilities"] = HostCapability.advertisement
            return try await client.post(route,body:payload)
        },cancel:{ flow in
            let cleanup = ServerClient(endpoint:client.endpoint,credential:client.credential)
            var payload = officePicker?.fields ?? agentPicker?.fields ?? picker?.fields ?? ["workspaceID":id]
            payload["flow"] = flow
            if let nextcloudRevision {
                payload["action"] = .string("nextcloudCancel")
                payload["revision"] = .number(Double(nextcloudRevision))
                payload["hostCapabilities"] = HostCapability.advertisement
            } else if officePicker != nil { payload["action"] = .string("ecosystemPickerCancel") }
            else if agentPicker != nil { payload["action"] = .string("googleDriveAgentPickerCancel") }
            else { payload["action"] = .string(picker == nil ? "oauthCancel" : "googleDrivePickerCancel") }
            let _: ComponentJSON? = try? await cleanup.post(route,body:payload)
        })
    }
}

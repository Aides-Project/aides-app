import AidesCore
import Foundation
import Vapor

func registerRemoteProjectEdits(_ api: RoutesBuilder, service: AidesService) {
    api.get("project-edit-devices") { request in
        let caller = try await service.authenticatedSession(request)
        guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
        let state = await service.store.snapshot()
        try caller.validate(in: state)
        return try json(state.app.devices.compactMap { device in
            state.context.remoteEdits.available(device.id, state: state) ? device.id : nil
        })
    }
    api.on(.POST, "project-edit-device", body: .collect(maxSize: "2mb")) { request in
        let caller = try await service.authenticatedSession(request)
        guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
        let call = try decode(RemoteEditCall.self, request)
        do {
            return try await json(service.remoteEditDevice(call, caller: caller))
        } catch let error as Abort { throw error }
        catch { throw Abort(.conflict, reason: "The project edit or device access changed.") }
    }
}

extension AidesService {
    func remoteEditDevice(_ call: RemoteEditCall, caller: WorkspaceSession) async throws -> RemoteEditReply {
        let deadline = ContinuousClock.now + .seconds(3)
        if let reply = try await store.deviceEditCall(call, caller: caller) { return reply }
        while .now < deadline {
            try await Task.sleep(for: .milliseconds(80))
            if let reply = try await store.nextDeviceEdit(caller) { return reply }
        }
        return .idle
    }
}

extension StateStore where State == ServerState {
    func nextDeviceEdit(_ caller: WorkspaceSession) throws -> RemoteEditReply? {
        let state = snapshot()
        try caller.validate(in: state)
        return try state.context.remoteEdits.next(caller, state: state)
    }

    /// Validate caller, live grant, source and issue a permit within a single
    /// actor turn. No network wait or model work can suspend this check.
    func deviceEditCall(_ call: RemoteEditCall, caller: WorkspaceSession) throws -> RemoteEditReply? {
        let state = snapshot()
        try caller.validate(in: state)
        let relay = state.context.remoteEdits
        switch call {
        case .poll(let workspace):
            guard workspace == caller.workspace else { throw Abort(.forbidden) }
            return try relay.inventory(caller, saved: [], available: [], state: state)
        case .inventory(let workspace, let saved, let available):
            guard workspace == caller.workspace else { throw Abort(.forbidden) }
            return try relay.inventory(caller, saved: saved, available: available, state: state)
        case .fetch(let job, let offset):
            return try relay.fetch(caller, job: job, offset: offset, state: state)
        case .upload(let part):
            return try relay.upload(caller, part: part, state: state)
        case .permit(let job, let item, let seal):
            return try relay.receive(caller, job: job, item: item, fingerprint: seal, data: nil, state: state)
        case .deliver(let job, let data):
            return try relay.receive(caller, job: job, item: nil, fingerprint: nil, data: data, state: state)
        }
    }
}

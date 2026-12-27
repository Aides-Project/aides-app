import AidesCore
import Foundation
import Vapor

func registerFileCopy(_ api: RoutesBuilder, service: AidesService) {
    api.on(.POST,"file-copy",body:.collect(maxSize:"8kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let call = try decode(FileCopyRequest.self, request)
        let reply: FileCopyReply
        do { reply = try await service.fileCopy(call,device:device) }
        catch { reply = FileCopyReply(copyFailure(error)) }
        guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
        return try json(reply)
    }
}

func copyFailure(_ error: any Error, writing: Bool = false) -> FileCopyStatus {
    if error as? ComponentAdapterError == .conflict || error as? AppleFailure == .conflict { return .conflict }
    if error as? AppleFailure == .partial { return .partial }
    // Revocation, timeout or cancellation after dispatch cannot prove that
    // the destination failed to commit. Do not invite a blind retry.
    if writing { return .unknown }
    if error is CancellationError { return .cancelled }
    if let transport = error as? ServiceTransportError {
        switch transport {
        case .timeout: return .timeout
        case .connection: return .offline
        case .limit: return .limit
        case .pagination,.response: return .unavailable
        case .address,.endpoint,.redirect,.request: return .denied
        }
    }
    if let issue = error as? AppleFailure {
        switch issue {
        case .offline: return .offline
        case .locked,.headless: return .locked
        case .unauthorized,.revoked,.invalid: return .denied
        case .tooLarge: return .limit
        case .cancelled: return .cancelled
        case .timeout: return .timeout
        case .busy: return .busy
        default: return .unavailable
        }
    }
    switch error as? ComponentAdapterError {
    case .unavailable: return .unavailable
    case .limit: return .limit
    case .failed: return .failed
    default: return .denied
    }
}

extension AidesService {
    func fileCopy(_ request: FileCopyRequest, device: UUID) async throws -> FileCopyReply {
        let state = await store.snapshot()
        let workspace = try Policy().page(device,in:state).workspace
        switch request {
        case .prepare(let plan):
            guard plan.valid, workspace == plan.source.workspace else { throw ComponentAdapterError.denied }
            return try await prepareCopy(plan,device:device)
        case .pending(let requested,let area,let project):
            guard requested == workspace else { throw ComponentAdapterError.denied }
            try state.requireArea(area)
            if let project { _ = try state.chatArea(area, projectID: project) }
            // Every pending grant must still pass both live endpoint checks.
            // Prior participants can reconcile an interrupted write by ID.
            let ids = state.pendingCopies(area:area,project:project)
            let recent = (state.components.fileCopies ?? [:]).filter { id, row in
                row.workspace == workspace && row.area == area && row.project == project &&
                    (row.origin == device || row.approver == device) && !ids.contains(id) &&
                    row.created > Date.now.addingTimeInterval(-86400)
            }.sorted { $0.value.created > $1.value.created }.prefix(12).map(\.key)
            return .init(.waiting,pending:ids,recent:recent)
        case .status(let requested,let id):
            guard requested == workspace else { throw ComponentAdapterError.denied }
            return try await copyStatus(id,device:device)
        case .cancel(let requested,let id):
            guard requested == workspace else { throw ComponentAdapterError.denied }
            let status = try await store.update { state -> FileCopyStatus in
                try state.requirePairedDevice(device)
                guard state.workspaceID == workspace, let row = state.components.fileCopies?[id],
                      row.workspace == workspace else { throw ComponentAdapterError.denied }
                if !row.status.running && row.status != .waiting { return row.status }
                let outcome: FileCopyStatus = row.status == .writing ? .unknown : .cancelled
                state.components.fileCopies?[id]?.status = outcome
                state.components.fileCopies?[id]?.step = nil
                state.context.copyApprovals[id] = nil
                return outcome
            }
            return .init(status,id:id)
        case .approve(let requested,let id,let approval):
            guard requested == workspace, let grant = state.lookupCopy(id) else {
                throw ComponentAdapterError.denied
            }
            // Commit before dispatch. Two simultaneous approvers cannot both
            // move this same pending proposal into the reading state.
            try await store.update { try $0.authorizeCopy(grant,device:device,approval:approval) }
            Task { await runCopy(grant,approver:device) }
            return .init(.reading,id:id)
        }
    }

    private func prepareCopy(_ plan: FileCopyPlan, device: UUID) async throws -> FileCopyReply {
        try await fileCopyQueue.begin()
        do {
            let source = try await resolveFileLocation(plan.source,item:plan.item,device:device)
            let target = try await resolveFileLocation(plan.target,item:plan.folder,device:device)
            let scope = try FileCopyScope(plan:plan,source:source,target:target,origin:device,state:await store.snapshot())
            let inspection = FileCopyEndpoint(service:self,scope:scope,id:UUID(),approver:nil,check:{ try scope.check($0) })
            guard case .folder(let version) = try await inspection.perform(.inspect(name:plan.name)) else {
                throw ComponentAdapterError.conflict
            }
            let grant = try FileCopyGrant(scope:scope,version:version)
            let review = try grant.review(for:device)
            try await store.update { try $0.registerCopy(grant) }
            FileCopyGrant.scheduleExpiry(id:grant.id,deadline:grant.deadline,store:store)
            try grant.check(await store.snapshot(),status:.waiting,approver:nil)
            await fileCopyQueue.finish()
            return .init(.waiting,id:grant.id,review:review)
        } catch {
            await fileCopyQueue.finish()
            throw error
        }
    }

    private func copyStatus(_ id: UUID, device: UUID) async throws -> FileCopyReply {
        let state = await store.snapshot()
        let grant = state.lookupCopy(id)
        try state.requirePairedDevice(device)
        guard let row = state.components.fileCopies?[id], row.workspace == state.workspaceID else {
            throw ComponentAdapterError.denied
        }
        guard let grant else {
            guard row.origin == device || row.approver == device else { throw ComponentAdapterError.denied }
            return .init(row.interrupted,id:id)
        }
        if row.status == .waiting {
            try grant.check(state,status:.waiting,approver:nil)
            return .init(.waiting,id:id,review:try grant.review(for:device))
        }
        guard row.origin == device || row.approver == device else { throw ComponentAdapterError.denied }
        return .init(row.status,id:id)
    }

    private func runCopy(_ grant: FileCopyGrant, approver: UUID) async {
        let scope = grant.scope, plan = scope.plan
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
        let auditScope = OperationScope(workspace:plan.source.workspace,device:scope.origin,
                                        area:plan.source.area,project:plan.source.project)
        var writing = false
        do {
            // Re-resolve both original device tickets. An offline endpoint,
            // expired listing, revoked permission or replacement stops the plan.
            let source = try await resolveFileLocation(plan.source,item:plan.item,device:scope.origin)
            let target = try await resolveFileLocation(plan.target,item:plan.folder,device:scope.origin)
            guard source.item == scope.source.item, target.item == scope.target.item,
                  source.location.actions.contains(.read), target.location.actions.contains(.create) else {
                throw ComponentAdapterError.denied
            }
            let reader = FileCopyEndpoint(service:self,scope:scope,id:grant.readID,approver:approver,
                check:{ try grant.check($0,status:.reading,approver:approver) })
            guard case .content(let data) = try await reader.perform(.read), data.count == scope.size else {
                throw ComponentAdapterError.conflict
            }
            let digest = ComponentAdapterHost.digest(data)
            try await store.update { try $0.startCopyWrite(grant,approver:approver) }
            writing = true
            let writer = FileCopyEndpoint(service:self,scope:scope,id:grant.writeID,approver:approver,
                check:{ try grant.check($0,status:.writing,approver:approver) })
            let result = try await writer.perform(.create(name:plan.name,version:grant.version,bytes:data))
            guard case .verified(let proof) = result, proof == digest else { throw ComponentAdapterError.unknown }
            try await store.update { state in
                try grant.check(state,status:.writing,approver:approver)
                state.components.fileCopies?[grant.id]?.status = .verified
                state.components.fileCopies?[grant.id]?.step = nil
                state.context.copyApprovals[grant.id] = nil
            }
            gateway.record(.init(scope:auditScope,id:grant.id,action:"file.copy",fingerprint:grant.seal,
                                 outcome:.completed,target:scope.target.location.device))
        } catch {
            let status = copyFailure(error,writing:writing)
            try? await store.update { state in
                guard let row = state.components.fileCopies?[grant.id], row.seal == grant.seal,
                      row.approver == approver, row.status.running else { return }
                state.components.fileCopies?[grant.id]?.status = status
                state.components.fileCopies?[grant.id]?.step = nil
                state.context.copyApprovals[grant.id] = nil
            }
            gateway.record(.init(scope:auditScope,id:grant.id,action:"file.copy",fingerprint:grant.seal,
                                 outcome:.failed,target:scope.target.location.device))
        }
    }
}

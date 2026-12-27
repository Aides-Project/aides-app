import AidesCore
import Foundation

/// No names, bytes, handles, provider metadata, credentials or review tokens
/// on disk. A restarted host can report an outcome, never replay a plan.
struct FileCopyReceipt: Codable, Sendable {
    let workspace, origin, area: UUID
    let project: UUID?
    let seal: String
    let created: Date
    var status: FileCopyStatus
    var approver, step: UUID?

    var interrupted: FileCopyStatus {
        switch status {
        case .writing: .unknown
        case .reading: .timeout
        case .waiting: .expired
        default: status
        }
    }
}

struct FileCopyScope: Sendable {
    let plan: FileCopyPlan
    let source, target: ResolvedFileLocation
    let origin: UUID
    let host: UUID?
    let handoff: Date
    let file: ResolvedLocationItem
    let size: Int

    init(plan: FileCopyPlan, source: ResolvedFileLocation, target: ResolvedFileLocation,
         origin: UUID, state: ServerState) throws {
        guard plan.valid, source.location.reference == plan.source, target.location.reference == plan.target,
              let file = source.item, file.actions.contains(.read), file.kind == "file", !file.version.isEmpty,
              source.location.actions.contains(.read), target.location.actions.contains(.create),
              source.operations[.read]?.automatic == false, target.operations[.create]?.automatic == false,
              (plan.folder == nil) == (target.item == nil),
              target.item == nil || (target.item?.kind == "folder" && target.item?.actions.contains(.create) == true)
        else { throw ComponentAdapterError.denied }
        guard let size = file.size, FileCopyPlan.accepts(bytes:size,at:target.provider) else {
            throw ComponentAdapterError.limit
        }
        for endpoint in [source,target] where endpoint.provider != .host && endpoint.provider != .apple {
            let available = ServiceHost.adapters.compactMap { $0 as? any FileCopyService.Type }.contains { adapter in
                adapter.routes.contains { $0.profile == endpoint.provider.rawValue }
            }
            guard available else { throw ComponentAdapterError.unavailable }
        }
        self.plan = plan
        self.source = source
        self.target = target
        self.origin = origin
        host = state.devices?.host
        handoff = state.context.resourceHandoffFloor
        self.file = file
        self.size = size
        try check(state)
    }

    func check(_ state: ServerState) throws {
        guard state.context.resourceHandoffFloor == handoff, state.devices?.host == host,
              try Policy().page(origin,in:state).workspace == plan.source.workspace else {
            throw ComponentAdapterError.denied
        }
        try source.check(in:state,device:origin)
        try target.check(in:state,device:origin)
        let tickets = state.context.fileLocationTickets
        guard try tickets.resolve(plan.item,reference:plan.source,device:origin) == source.item,
              try tickets.item(plan.folder,reference:plan.target,device:origin) == target.item else {
            throw ComponentAdapterError.denied
        }
        for location in [source,target] {
            guard location.binding.area == plan.source.area, location.areaEpoch == state.componentEpoch(location.binding),
                  location.binding.projects.isEmpty || plan.source.project.map(location.binding.projects.contains) == true
            else { throw ComponentAdapterError.denied }
            if let key = location.settings["connection"]?.uuid {
                guard let row = state.components.connections[key], !(try HostAccount.decode(row)).expired else {
                    throw ComponentAdapterError.denied
                }
            }
        }
    }
}

struct FileCopyGrant: Sendable {
    let scope: FileCopyScope
    let id = UUID(), readID = UUID(), writeID = UUID()
    let version: String
    let seal: String
    let deadline = ContinuousClock.now + .seconds(120)
    private let nonce = Host.token()

    init(scope: FileCopyScope, version: String) throws {
        guard !version.isEmpty, version.utf8.count <= 4096 else { throw ComponentAdapterError.conflict }
        self.scope = scope
        self.version = version
        seal = try TaskBasis.fingerprint([id.uuidString, scope.origin.uuidString, scope.host?.uuidString ?? "",
            TaskBasis.fingerprint(scope.plan), scope.file.version, String(scope.size), version,
            readID.uuidString, writeID.uuidString])
    }

    func review(for device: UUID) throws -> FileCopyReview {
        let target = scope.target
        let folder = target.item?.name ?? target.location.outputRoot ?? target.location.root
        return FileCopyReview(source:scope.source.location,target:target.location,origin:scope.origin,host:scope.host,
            original:scope.file.name,destination:folder,name:scope.plan.name,bytes:scope.size,
            approval:try TaskBasis.fingerprint([seal,device.uuidString,nonce]))
    }

    func check(_ state: ServerState, status: FileCopyStatus, approver: UUID?) throws {
        try scope.check(state)
        if let approver { try state.requirePairedDevice(approver) }
        let step = status == .reading ? readID : status == .writing ? writeID : nil
        guard .now < deadline, state.context.copyApprovals[id]?.seal == seal,
              let row = state.components.fileCopies?[id], row.workspace == scope.plan.source.workspace,
              row.origin == scope.origin, row.status == status, row.seal == seal, row.approver == approver,
              row.step == step, (approver != nil) == status.running else { throw ComponentAdapterError.denied }
    }

    func involves(_ bindings: Set<UUID>) -> Bool {
        [scope.source,scope.target].contains { endpoint in
            bindings.contains(endpoint.binding.id) ||
                endpoint.operations.values.contains { bindings.contains($0.page.id) }
        }
    }

    /// Never retain a resolved location (or the grant) in a sleeping task.
    static func scheduleExpiry(id: UUID, deadline: ContinuousClock.Instant, store: StateStore<ServerState>) {
        Task { [weak store] in
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            while await store?.snapshot().context.copyApprovals[id]?.deadline == deadline {
                do {
                    try await store?.update { state in
                        if state.context.copyApprovals[id]?.deadline == deadline { state.context.copyApprovals[id] = nil }
                    }
                    return
                } catch {
                    // The deadline already blocks use, including after a failed commit.
                    do { try await Task.sleep(for:.seconds(30)) } catch { return }
                }
            }
        }
    }
}

/// Per-process rate limiter. Sensitive proposals belong exclusively to
/// the volatile workspace context, so revocation can erase them atomically.
actor FileCopyQueue {
    private var attempts = [ContinuousClock.Instant]()
    private var preparing = 0

    func begin() throws {
        attempts.removeAll { $0 <= .now - .seconds(60) }
        guard attempts.count < 12, preparing < 4 else { throw AppleFailure.busy }
        attempts.append(.now)
        preparing += 1
    }

    func finish() { preparing -= 1 }
}

extension ServerState {
    func lookupCopy(_ id: UUID) -> FileCopyGrant? {
        guard let grant = context.copyApprovals[id], .now < grant.deadline else { return nil }
        return grant
    }

    func pendingCopies(area: UUID, project: UUID?) -> [UUID] {
        context.copyApprovals.values.compactMap { grant in
            let scope = grant.scope.plan.source
            guard scope.area == area, scope.project == project,
                  (try? grant.check(self,status:.waiting,approver:nil)) != nil else { return nil }
            return grant.id
        }
    }

    mutating func revokeFileLocations(_ bindings: Set<UUID>) {
        guard !bindings.isEmpty else { return }
        context.fileLocationTickets.revoke(bindings)
        revokeCopyApprovals(bindings)
    }

    mutating func revokeCopyApprovals(_ bindings: Set<UUID>, device: UUID? = nil) {
        guard !bindings.isEmpty || device != nil else { return }
        for (id, grant) in context.copyApprovals {
            let scope = grant.scope
            let participant = device.map { idToRevoke in
                idToRevoke == scope.origin || idToRevoke == scope.host ||
                idToRevoke == scope.source.location.device || idToRevoke == scope.target.location.device ||
                idToRevoke == components.fileCopies?[id]?.approver
            } ?? false
            guard participant || grant.involves(bindings) else { continue }
            context.copyApprovals[id] = nil
            guard let row = components.fileCopies?[id], row.seal == grant.seal else { continue }
            // Once the destination has been dispatched, never promise that it did not write.
            switch row.status {
            case .waiting: components.fileCopies?[id]?.status = .expired
            case .reading: components.fileCopies?[id]?.status = .denied
            case .writing: components.fileCopies?[id]?.status = .unknown
            default: continue
            }
            components.fileCopies?[id]?.step = nil
        }
    }

    mutating func registerCopy(_ grant: FileCopyGrant) throws {
        try grant.scope.check(self)
        var rows = components.fileCopies ?? [:]
        guard rows[grant.id] == nil, .now < grant.deadline else { throw ComponentAdapterError.denied }
        context.copyApprovals = context.copyApprovals.filter { $0.value.deadline > .now }
        guard context.copyApprovals.count < 24 else { throw AppleFailure.busy }
        context.copyApprovals[grant.id] = grant
        rows = rows.filter { $0.value.created > Date.now.addingTimeInterval(-86400) }
        if rows.count >= 256, let oldest = rows.min(by: { $0.value.created < $1.value.created }) {
            rows.removeValue(forKey:oldest.key)
        }
        rows[grant.id] = .init(workspace:grant.scope.plan.source.workspace,origin:grant.scope.origin,
                               area:grant.scope.plan.source.area,project:grant.scope.plan.source.project,seal:grant.seal,
                               created:.now,status:.waiting)
        components.fileCopies = rows
    }

    mutating func authorizeCopy(_ grant: FileCopyGrant, device: UUID, approval: String) throws {
        try grant.check(self,status:.waiting,approver:nil)
        try requirePairedDevice(device)
        guard try grant.review(for:device).approval == approval else { throw ComponentAdapterError.denied }
        let active = components.fileCopies?.values.filter {
            $0.status.running && $0.created.addingTimeInterval(120) > .now
        }.count ?? 0
        guard active < 4 else { throw AppleFailure.busy }
        components.fileCopies?[grant.id]?.approver = device
        components.fileCopies?[grant.id]?.step = grant.readID
        components.fileCopies?[grant.id]?.status = .reading
    }

    mutating func startCopyWrite(_ grant: FileCopyGrant, approver: UUID) throws {
        try grant.check(self,status:.reading,approver:approver)
        components.fileCopies?[grant.id]?.step = grant.writeID
        components.fileCopies?[grant.id]?.status = .writing
    }
}

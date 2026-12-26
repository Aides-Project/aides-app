import AidesCore
import Foundation
import Vapor

/// Private read previews expire in memory. They never enter Run events or model input.
actor FileViews {
    let pages = FolderPageRelay()
    private var pending: [UUID:(Date,Data)] = [:]
    func put(_ bytes:Data,for id:UUID) {
        pending = pending.filter { $0.value.0 > .now }
        if pending.count >= 16 { pending.removeAll() }
        pending[id] = (.now.addingTimeInterval(120),bytes)
    }
    func take(_ id:UUID) -> Data? {
        guard let pair = pending.removeValue(forKey:id), pair.0 > .now else { return nil }
        return pair.1
    }
}

extension AidesService {
    private func artifact(_ task:UUID, message:UUID?, device:UUID) async throws -> Data {
        try await store.inspect { state,tx in
            try state.requirePairedDevice(device)
            guard let run = state.runs.first(where:{ $0.id == task }),
                  let chat = state.app.chats.first(where:{ $0.id == run.chatID && $0.archivedAt == nil })
            else { throw Abort(.conflict) }
            if let message {
                guard let copy = chat.messages.first(where:{ $0.id == message && $0.role == .assistant }),
                      !copy.text.isEmpty, copy.text.utf8.count <= 65536 else { throw Abort(.badRequest) }
                return Data(copy.text.utf8)
            }
            guard let request = state.context.requests[task], let work = request.projectWork else { throw Abort(.conflict) }
            let book = try TaskLedger(tx).operations(run,in:state)
            let grant = try Policy().current(request,in:state)
            let bytes = try OperationGateway.report(plan:work,book:book,script:grant.digest)
            guard book.entries.contains(where:{ $0.operation.action == .verifyReport && $0.status == .verified }),
                  book.entries.contains(where:{ $0.operation.action == .createReport && $0.status == .verified &&
                      $0.payloadDigest == LocalImport.digest(bytes) }) else { throw Abort(.conflict) }
            return bytes
        }
    }

    func deviceCall(_ call:DeviceCall,device:UUID) async throws -> DeviceReply {
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:host.directory))
        let snapshot = await store.snapshot()
        let principal = try gateway.policy.page(device,in:snapshot)
        guard principal.workspace == call.workspace else { throw Abort(.forbidden) }
        let current = snapshot.devices ?? DeviceBoard()
        if call.action == .browseFolder || call.action == .deliverFolderPage {
            var reply = DeviceReply(current)
            if call.action == .browseFolder {
                guard let query = call.pageQuery else { throw Abort(.badRequest) }
                let probe = FolderPageProbe(requester: device, query: query)
                _ = try gateway.policy.folderPage(probe, in: snapshot)
                reply.page = try await fileViews.pages.browse(probe)
                let latest = await store.snapshot()
                try latest.requirePairedDevice(device)
                _ = try gateway.policy.folderPage(probe, in: latest)
                reply.board = latest.devices ?? DeviceBoard()
            } else {
                guard let id = call.pageID else { throw Abort(.badRequest) }
                try await fileViews.pages.deliver(id, page: call.page, from: device, state: snapshot)
            }
            return reply
        }
        if call.action == .poll {
            var board = current
            if current.needsAccessRefresh(in:snapshot) || current.tickets.contains(where:{
                [.pending,.approved,.dispatched].contains($0.status) && $0.basis.expires <= .now
            }) {
                board = try await store.update { state in
                    try gateway.fileAction(call,device:device,local:false,payload:nil,state:&state).board
                }
            }
            var reply = DeviceReply(board)
            do {
                reply.systemProbe = try await SystemSampleRelay.shared.poll(call, from:device, in:store, board:board)
            } catch ComponentAdapterError.denied {
                throw Abort(.forbidden)
            }
            if call.systemDelivery == nil {
                reply.pageProbes = await fileViews.pages.poll(device, state: await store.snapshot())
            }
            let latest = await store.snapshot()
            try latest.requirePairedDevice(device)
            reply.pageProbes = reply.pageProbes?.filter { (try? gateway.policy.folderPage($0, in: latest)) != nil }
            guard latest.workspaceID == call.workspace else { throw Abort(.forbidden) }
            reply.board = latest.devices ?? DeviceBoard()
            if let grant = reply.systemProbe?.grant ?? call.systemDelivery?.probe.grant {
                guard reply.board.host != device, reply.board.profiles.contains(where:{
                    $0.id == device && $0.systemAvailable && $0.systemGrant == grant
                }) else { throw Abort(.forbidden) }
            }
            return reply
        }
        guard call.systemDelivery == nil else { throw Abort(.badRequest) }
        var onHost = false
        if call.action == .register, let proof = call.localProof {
            guard call.profile?.id == device,
                  host.consumeDesktopProof(proof, workspace: principal.workspace, device: device)
            else { throw Abort(.forbidden) }
            onHost = true
        }
        let page: FolderPage?
        if call.action == .planFromPage {
            page = try await fileViews.pages.recheck(call, requester: device, state: snapshot)
        } else {
            guard call.pageID == nil, call.page == nil else { throw Abort(.badRequest) }
            page = nil
        }
        var payload: Data?
        if call.action == .plan, call.operation == .save, let run = call.run {
            payload = try await artifact(run,message:call.artifact,device:device)
        }
        if call.action == .check, let t = current.tickets.first(where:{ $0.id == call.decision?.id }),
           t.basis.action == .save, t.basis.target == device {
            payload = try await artifact(t.basis.run,message:t.basis.artifact,device:device)
        }
        let local = onHost, bytes = payload
        let reply = try await store.update { state -> DeviceReply in
            try gateway.fileAction(call,device:device,local:local,payload:bytes,state:&state,page:page)
        }
        if let id = call.decision?.id {
            if call.action == .receipt, let bytes = call.data { await fileViews.put(bytes,for:id) }
            if call.action == .view, let data = await fileViews.take(id) {
                // The one-shot payload lives in another actor. Recheck the
                // grant after retrieving it, including any intervening revoke.
                var latest = await store.snapshot()
                let checked = try gateway.fileAction(call,device:device,local:false,payload:nil,state:&latest)
                return DeviceReply(checked.board,data:data)
            }
        }
        return reply
    }
}

extension OperationGateway {
    func fileAction(_ input:DeviceCall,device:UUID,local:Bool,payload:Data?,state:inout ServerState,page:FolderPage? = nil) throws -> DeviceReply {
        let scope = try policy.page(device,in:state)
        guard scope.workspace == input.workspace else { throw Abort(.forbidden) }
        var board = state.devices ?? DeviceBoard()
        board.refreshAccess(in:state)
        for i in board.tickets.indices where board.tickets[i].basis.expires <= .now &&
            [.pending,.approved,.dispatched].contains(board.tickets[i].status) { board.tickets[i].stop() }
        switch input.action {
        case .register:
            guard var p = input.profile, p.id == device, p.version == 1,
                  DeviceAlias.valid(p.alias) else { throw Abort(.badRequest) }
            let previous = board.profiles.first { $0.id == device }
            guard input.accessVersion == nil || input.accessVersion == 1 else { throw Abort(.upgradeRequired) }
            // The first registration can seed an untouched alias on a legacy client.
            // Heartbeats and desktop proofs can never overwrite a workspace edit.
            guard let alias = board.aliases?.first(where: { $0.id == device }) else { throw Abort(.conflict) }
            if previous == nil, alias.editor == nil, !p.alias.isEmpty {
                board.storeAlias(DeviceAlias(device, value: p.alias))
            } else {
                p.alias = alias.value
            }
            board.registerAccess(&p, previous:previous, managed:input.accessVersion == 1)
            if let grant = p.grant, previous?.grant != grant {
                guard p.enabled else { throw Abort(.forbidden) }
                try policy.validateInventory(grant, workspace:input.workspace, device:device, in:state)
            }
            guard p.enabled || p.grant == nil else { throw Abort(.forbidden) }
            // A second desktop may have registered between the poll and the
            // proof. Never let an automatic repair transfer an existing role.
            if local, input.conditionalHostProof == true, let host = board.host, host != device {
                throw Abort(.conflict)
            }
            p.verifiedHost = local || previous?.verifiedHost == true
            p.description = p.description ?? previous?.description
            if (local && board.host != device) || previous?.verifiedHost != p.verifiedHost ||
                previous?.alias != p.alias || previous?.description != p.description {
                board.advanceAccess()
            }
            if local { board.host = device }
            if let old = board.profiles.first(where:{ $0.id == device }), old.grant != p.grant {
                guard p.grant == nil || old.grant?.version != p.grant?.version else { throw Abort(.conflict) }
                board.invalidate(device, targetOnly:true)
            }
            p.lastSeen = .now
            board.profiles.removeAll { $0.id == device }
            board.profiles.append(p)
        case .setAlias:
            try policy.editAlias(input, device: device, board: &board, state: state)
        case .access:
            try policy.editAccess(input, device:device, board:&board, state:state)
        case .plan, .planFromPage:
            guard let run = input.run, let pin = state.context.requests[run],
                  let chat = state.app.chats.first(where:{ $0.id == pin.scope.chatID }),
                  let action = input.operation, let target = input.target,
                  let grant = board.profiles.first(where:{ $0.id == target })?.grant,
                  grant.version == input.grant, action != .save || payload != nil,
                  !board.tickets.contains(where:{ $0.basis.run == run && [.approved,.dispatched,.pending,.unknown].contains($0.status) })
            else { throw Abort(.conflict) }
            let inventory: FolderGrant
            if input.action == .planFromPage {
                guard let page, page.probe.rechecking == input.pageID, input.pageID != nil, page.probe.requester == device,
                      page.probe.query.chat == chat.id, let snapshot = page.inventory(for: grant),
                      try policy.folderPage(page.probe, in: state) == grant else { throw Abort(.conflict) }
                inventory = snapshot
            } else {
                inventory = grant
            }
            let steps = try policy.steps(input,action:action,grant:inventory)
            let basis = FileBasis(run:run,caller:device,origin:pin.deviceID,grant:grant,policy:chat.approval?.version,
                                  action:action,steps:steps,artifact:input.artifact,data:payload,inventoryPage:page?.probe.id)
            _ = try policy.validated(basis,in:state,board:board)
            if board.tickets.count >= 128 {
                guard let done = board.tickets.firstIndex(where:{ [.verified,.failed,.denied].contains($0.status) && $0.basis.expires < .now })
                else { throw Abort(.tooManyRequests) }
                board.tickets.remove(at:done)
            }
            board.tickets.append(FileTicket(basis,fingerprint:try TaskBasis.fingerprint(basis)))
        case .poll: break
        default:
            guard let decision = input.decision, let i = board.tickets.firstIndex(where:{ $0.id == decision.id }) else {
                throw Abort(.notFound)
            }
            var t = board.tickets[i]
            let b = t.basis
            guard t.sequence == decision.sequence, decision.fingerprint == t.fingerprint,
                  try TaskBasis.fingerprint(b) == t.fingerprint else { throw Abort(.conflict) }
            if input.action == .cancel {
                guard [.pending,.approved,.dispatched].contains(t.status) else { throw Abort(.conflict) }
                t.stop()
            } else {
                _ = try policy.validated(b,in:state,board:board)
                if let approver = t.approver { try state.requireDeviceParticipant(approver) }
                switch input.action {
                case .decide:
                    guard t.status == .pending else { throw Abort(.conflict) }
                    t.approver = device
                    if decision.approve {
                        t.status = t.outcomes.contains(.ready) ? .approved : .verified
                        t.sequence += 1
                    } else { t.stop() }
                case .claim:
                    guard b.target == device, t.status == .approved, t.approver != nil,
                          board.profiles.first(where:{ $0.id == device })?.available == true else { throw Abort(.forbidden) }
                    t.dispatch = UUID()
                    t.status = .dispatched
                    t.sequence += 1
                case .check, .receipt:
                    guard b.target == device, t.status == .dispatched, let lease = t.dispatch,
                          lease == input.dispatch, t.approver != nil, let j = input.index, t.outcomes.firstIndex(of:.ready) == j,
                          board.profiles.first(where:{ $0.id == device })?.available == true else { throw Abort(.forbidden) }
                    if input.action == .check {
                        if b.action == .save {
                            guard let payload, payload.count == b.bytes, LocalImport.digest(payload) == b.digest else { throw Abort(.conflict) }
                        }
                        return DeviceReply(board,data:payload)
                    }
                    guard let outcome = input.outcome, [.done,.skipped,.failed,.unknown].contains(outcome) else { throw Abort(.badRequest) }
                    if b.action == .save && outcome == .done && input.digest != b.digest { throw Abort(.conflict) }
                    if b.action == .read && outcome == .done {
                        guard let data = input.data, data.count <= 65536, LocalImport.digest(data) == input.digest else { throw Abort(.conflict) }
                    } else if input.data != nil { throw Abort(.badRequest) }
                    t.outcomes[j] = outcome
                    t.sequence += 1
                    if outcome == .unknown {
                        t.status = .unknown
                        t.outcomes = t.outcomes.map { $0 == .ready ? .unattempted : $0 }
                    } else if !t.outcomes.contains(.ready) { t.status = t.outcomes.contains(.failed) ? .failed : .verified }
                case .view:
                    guard b.action == .read, t.status == .verified, device == b.caller else { throw Abort(.forbidden) }
                default: throw Abort(.badRequest)
                }
            }
            board.tickets[i] = t
        }
        state.devices = board
        return DeviceReply(board)
    }
}

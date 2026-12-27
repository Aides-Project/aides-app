import AidesCore
import Darwin
import Foundation

private extension ProjectEditChoice.Selection {
    /// Atomic consumption precedes preview. A different client cannot steal
    /// the selection even if it learns the opaque ticket.
    static func consumeLocal(_ request: ProjectEditRequest, run: UUID, device: UUID,
                             workspace: URL, scope: ProjectEditScope) throws -> Self {
        let key = request.ticket.uuidString
        return try ProjectEditChoice.withTickets(in: workspace) { parent in
            let file = openat(parent, key, O_NOFOLLOW | O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { throw ProjectIO.missing }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat(), current = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0,
                  info.st_size <= ProjectEditChoice.ticketLimit,
                  let data = try handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
                  let selected = try? AppJSON.decoder().decode(Self.self, from: data),
                  selected.choice.run == run, selected.choice.device == device,
                  device == scope.grant.grantor, selected.choice.binding == scope.grant.binding.id,
                  selected.root.identity == scope.root.identity, selected.root.name == nil,
                  (0...ProjectEditChoice.lifetime).contains(Date.now.timeIntervalSince(selected.issued)),
                  fstatat(parent, key, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  unlinkat(parent, key, 0) == 0 else { throw ProjectIO.changed }
            try selected.choice.validate()
            return selected
        }
    }
}

private struct EditPreview {
    let root: ComponentFilePin
    var pins = [UUID: ComponentFilePin]()
    var budget = ProjectEditChoice.totalLimit

    mutating func item(_ input: ProjectEditInput, pin: ComponentFilePin?, candidate: String?) throws -> ProjectEditItem {
        let text = candidate ?? input.text
        var size = 0
        func disabled(_ reason: String) -> ProjectEditItem {
            .init(id: input.id, kind: input.kind, name: input.name, destination: input.destination,
                  before: nil, after: nil, beforeDigest: nil, afterDigest: nil, beforeBytes: size,
                  afterBytes: input.kind == .move ? size : text?.utf8.count ?? 0,
                  status: .unavailable, reason: reason)
        }
        // A legacy, explicitly confirmed proposal cannot expose private
        // content or names that a running tool cannot safely preview.
        guard ProjectEditRiskPolicy.target(input.name) != .blocked,
              input.destination.map(ProjectEditRiskPolicy.target) != .blocked,
              text.map(ProjectEditRiskPolicy.content) != .blocked else { return disabled("unreadable") }
        // An enclosing directory's rename permission alone is insufficient
        // to approve replacing a file the current account cannot write.
        let writable = try root.withParent { fd in
            faccessat(fd, ".", W_OK | X_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 &&
            (input.kind == .create || faccessat(fd, input.name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0)
        }
        guard writable else { return disabled("unreadable") }
        var original: String?
        if input.kind != .create {
            guard let pin else { return disabled("unreadable") }
            guard let live = try? root.withParent({ try root.child(input.name, at: $0) }),
                  live.identity == pin.identity, live.name == pin.name, live.version == pin.version,
                  live.size == pin.size else { return disabled("conflict") }
            size = live.size
            guard size <= ProjectEditChoice.fileLimit, size <= budget else { return disabled("limit") }
            guard let data = try? live.chunk(0..<size) else { return disabled("unreadable") }
            guard !data.contains(0), let source = String(data: data, encoding: .utf8) else { return disabled("binary") }
            guard ProjectEditRiskPolicy.content(source) != .blocked else { return disabled("unreadable") }
            if input.kind == .modify, let text, data == Data(text.utf8) { return disabled("unchanged") }
            original = source
            pins[input.id] = live
        }
        if let output = input.kind == .create ? input.name : input.destination {
            do { try root.withParent { try FileSaveDisk.vacant(output, in: $0) } }
            catch { return disabled("conflict") }
        }
        let after = input.kind == .move ? original : text
        let cost = size + (after?.utf8.count ?? 0)
        guard cost <= budget else { return disabled("limit") }
        budget -= cost
        return ProjectEditItem(id: input.id, kind: input.kind, name: input.name, destination: input.destination,
            before: original, after: after, beforeDigest: original.map { LocalImport.digest(Data($0.utf8)) },
            afterDigest: after.map { LocalImport.digest(Data($0.utf8)) }, beforeBytes: size,
            afterBytes: after?.utf8.count ?? 0, status: .pending)
    }
}

extension OperationGateway {
    func prepareEdits(run: UUID, request: ProjectEditRequest, device: UUID, state: ServerState) throws -> ProjectEditRecord {
        let scope = try policy.projectEdits(run: run, device: device, state: state, workspace: registry.workspace)
        return try observed("project.edits.prepare", scope: scope.scope, target: scope.grant.grantor,
                            key: request.ticket.uuidString) {
            let selection = try ProjectEditChoice.Selection.consumeLocal(request, run: run, device: device,
                                                                        workspace: registry.workspace, scope: scope)
            return try preview(run: run, scope: scope, requester: device, inputs: selection.choice.items,
                               pins: selection.pins, state: state)
        }
    }

    /// Remote and local requesters can use a scoped selection. A ticket
    /// for a directory permits new names only, never reading its children.
    func prepareSubmittedEdits(run: UUID, submission: ProjectEditSubmission, device: UUID,
                               state: inout ServerState) throws -> ProjectEditRecord {
        let scope = try policy.projectEdits(run: run, device: device, state: state, workspace: registry.workspace)
        return try observed("project.edits.prepare", scope: scope.scope, target: scope.grant.grantor,
                            key: TaskBasis.fingerprint(submission.tickets)) {
            guard submission.target == scope.grant.grantor, submission.binding == scope.grant.binding.id
            else { throw ProjectIO.changed }
            var pins = [UUID: ComponentFilePin]()
            for (item, ticket) in zip(submission.items, submission.tickets) {
                guard let choice = state.context.resourceChoices[ticket], choice.id == ticket,
                      choice.target == submission.target, choice.area == scope.grant.area,
                      choice.request["project"]?.uuid == scope.grant.project,
                      choice.request["binding"]?.uuid == submission.binding,
                      choice.request["run"]?.uuid == run,
                      choice.request["folder"]?.boolValue == (item.kind == .create) else { throw ProjectIO.changed }
                let pin = try choice.resolve("projectEdit", device: device, state: state)
                guard pin.identity == scope.root.identity else { throw ProjectIO.changed }
                if item.kind == .create {
                    guard pin.name == nil else { throw ProjectIO.changed }
                } else {
                    guard let name = pin.name, name.utf8.elementsEqual(item.name.utf8) else { throw ProjectIO.changed }
                    pins[item.id] = pin
                }
            }
            let result = try preview(run: run, scope: scope, requester: device, inputs: submission.items,
                                     pins: pins, state: state)
            for ticket in submission.tickets { state.context.resourceChoices[ticket] = nil }
            return result
        }
    }

    private func preview(run: UUID, scope: ProjectEditScope, requester: UUID, inputs: [ProjectEditInput],
                         pins: [UUID: ComponentFilePin], state: ServerState) throws -> ProjectEditRecord {
        guard inputs.allSatisfy({ scope.allows($0.kind, path: $0.name, destination: $0.destination) })
        else { throw ProjectIO.changed }
        let drafts = try ProjectEditCandidates.resolve(run: run, items: inputs, state: state)
        guard Set(drafts.keys) == Set(inputs.filter(\.model).map(\.id)),
              drafts.values.allSatisfy({ $0.utf8.count <= ProjectEditChoice.fileLimit && !$0.utf8.contains(0) })
        else { throw ProjectIO.changed }
        var preview = EditPreview(root: scope.root)
        let items = try inputs.map { input in
            try Task.checkCancellation()
            return try preview.item(input, pin: pins[input.id], candidate: drafts[input.id])
        }
        let now = Date.now
        let plan = ProjectEditPlan(id: UUID(), run: run, project: scope.grant.project, device: scope.grant.grantor,
            undoOf: nil, expires: now.addingTimeInterval(OperationLimits.approvalLifetime),
            recoveryExpires: now.addingTimeInterval(86400), sequence: 1, fingerprint: "", items: items)
        return try scope.record(plan, requester: requester, pins: preview.pins)
    }

    /// Accept only an exact inverse of a verified receipt. An unavailable
    /// item stays visible for review but cannot be added to the approval.
    func reverseEdits(_ record: ProjectEditRecord, device: UUID, state: ServerState,
                      items: [ProjectEditItem], pins: [UUID: ComponentFilePin]) throws -> ProjectEditRecord {
        let scope = try policy.projectEdits(run: record.plan.run, device: device, state: state,
                                            workspace: registry.workspace, checking: record)
        let original = record.plan
        let verified = original.items.reversed().filter { $0.status == .verified }
        guard original.undoOf == nil, !items.isEmpty, items.count == verified.count else { throw ProjectIO.changed }
        for (old, new) in zip(verified, items) {
            let inverse: ProjectEditKind = switch old.kind {
            case .create: .delete
            case .delete: .create
            case .move: .move
            case .modify: .modify
            }
            guard let receipt = record.results[old.id], receipt.status == .verified, new.id == old.id,
                  new.status == .unavailable || (new.status == .pending && pins[old.id] == receipt.pin),
                  new.kind == inverse, new.name == old.destination ?? old.name,
                  new.destination == (old.kind == .move ? old.name : nil),
                  new.before == old.after, new.after == old.before,
                  new.beforeDigest == old.afterDigest, new.afterDigest == old.beforeDigest,
                  new.beforeBytes == old.afterBytes, new.afterBytes == old.beforeBytes else {
                throw ProjectIO.changed
            }
        }
        let expiry = min(original.recoveryExpires, Date.now.addingTimeInterval(OperationLimits.approvalLifetime))
        let plan = ProjectEditPlan(id: UUID(), run: original.run, project: original.project, device: original.device,
            undoOf: original.id, expires: expiry, recoveryExpires: original.recoveryExpires,
            sequence: 1, fingerprint: "", items: items)
        var undo = try scope.record(plan, requester: device, pins: pins)
        undo.results = record.results
        return undo
    }
}

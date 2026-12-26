import AidesCore
import Foundation

/// Approval input, human-readable details and agent evidence are ephemeral.
/// Drive and Gmail views and local drafts reuse the installation/device-bound
/// approval, without acquiring Apple capabilities or using the Apple broker.
/// A restart or expiry cannot recreate a user's decision or replay the action.
struct AppleReview: Sendable {
    static func isPrivate(_ row: CJ) -> Bool {
        row["apple"] == .bool(true) || row["driveView"] == .bool(true) || row["serviceView"] == .bool(true) ||
            row["draftView"] == .bool(true) || row["gmailView"] == .bool(true)
    }

    func validSource(in state: ServerState) -> Bool {
        if let serviceView, !serviceView.valid(in: state) { return false }
        if let payload = fields["payload"], let claim = payload["contactHandoff"] {
            guard let key = claim["approval"]?.uuid, let origin = state.context.contactOffers[key]?.origin else {
                return false
            }
            return (try? CardEmailOffer.validate(payload, device: origin, in: state)) != nil
        }
        guard let payload = fields["payload"], payload["operation"] == .string("localdraft"),
              payload["selectionSource"] != nil else { return true }
        return (try? SelectionSourceGrant.check(payload, in: state)) != nil
    }

    static let mapReceipt = CJ.object(["status":.string("Completed. View the temporary Apple Maps card in task operation details.")])
    let fields: [String:CJ]
    let expires: Date
    let pin: String
    var serviceView: ServiceDisplayUse?

    static func scheduleExpiry(_ id: UUID, store: StateStore<ServerState>) {
        Task { [weak store] in
            guard let expiry = await store?.snapshot().context.appleReviews[id]?.expires else { return }
            do { try await Task.sleep(for:.seconds(max(0,min(300,expiry.timeIntervalSinceNow)))) } catch { return }
            while let store, await store.snapshot().context.appleReviews[id]?.expires == expiry {
                do {
                    try await store.update { state in
                        if state.context.appleReviews[id]?.expires == expiry { state.pruneAppleReviews(expiring:id) }
                    }
                    return
                } catch {
                    do { try await Task.sleep(for:.seconds(30)) } catch { return }
                }
            }
        }
    }
}

extension ServerState {
    private func appleReviewPin(_ row: CJ) throws -> String {
        let gmail = row["gmailView"] == .bool(true)
        let service = row["serviceView"] == .bool(true)
        if row["draftView"] == .bool(true) || gmail || service {
            // Legacy mail installations do not require Apple provenance.
            // The existing page grant pins the host, package, account and
            // both binding generations even for a local-only workspace.
            guard let pageID = row["page"]?.uuid, let origin = row["device"]?.uuid,
                  let digest = row["digest"]?.stringValue, let hostGrant = row["hostGrant"]?.stringValue,
                  row["source"] == .string("view"),
                  row["executionDevice"]?.uuid == devices?.host else { throw ComponentAdapterError.denied }
            try requirePairedDevice(origin)
            if let host = devices?.host { try requirePairedDevice(host) }
            let page = try activeBinding(pageID)
            let connector = try pageConnector(page)
            let grant = try pageGrant(page, connector)
            guard service || (gmail ? connector.entry == "gmail" : row["operation"] == .string("localdraft")),
                  row["binding"] == .id(connector.id), row["pageGrant"] == .string(grant)
            else { throw ComponentAdapterError.denied }
            return try TaskBasis.fingerprint([origin.uuidString, digest, hostGrant, grant])
        }
        guard let workspaceID, let device = row["device"]?.uuid, let target = row["executionDevice"]?.uuid,
              let bindingID = row["binding"]?.uuid, let grant = row["hostGrant"]?.stringValue,
              let digest = row["digest"]?.stringValue, let operation = row["operation"]?.stringValue,
              let settings = components.settings[bindingID] else { throw ComponentAdapterError.denied }
        try requirePairedDevice(device)
        try requirePairedDevice(target)
        if let approver = row["approver"]?.uuid { try requirePairedDevice(approver) }
        let binding = try activeBinding(bindingID)
        guard let package = installed?[binding.component], binding.generation == row["generation"]?.uuid,
              binding.version == row["version"]?.intValue else { throw ComponentAdapterError.denied }
        var fields = [workspaceID.uuidString, devices?.host?.uuidString ?? "", device.uuidString, target.uuidString,
                      grant, digest, operation, String(context.resourceHandoffFloor.timeIntervalSince1970),
                      components.areaEpochs?[binding.area]?.uuidString ?? "",
                      try package.appleProvenance(), try TaskBasis.fingerprint(binding), try agentGrant(binding,settings)]
        if let page = row["page"]?.uuid {
            fields.append(try pageGrant(activeBinding(page),binding))
        }
        if let project = row["project"]?.uuid {
            _ = try chatArea(binding.area,projectID:project)
            fields.append(project.uuidString)
        }
        return try TaskBasis.fingerprint(fields)
    }

    mutating func retainAppleReview(_ row: inout [String:CJ], id: UUID, map: CJ? = nil,
                                    serviceView: ServiceDisplayUse? = nil) throws {
        guard (row["serviceView"] == .bool(true)) == (serviceView != nil) else { throw ComponentAdapterError.denied }
        if let serviceView {
            guard row["binding"] == .id(serviceView.bindingID), row["operation"] == serviceView.operation["id"],
                  serviceView.valid(in: self) else { throw ComponentAdapterError.denied }
        }
        guard context.appleReviews.count < 32 || context.appleReviews[id] != nil else {
            throw ComponentAdapterError.limit
        }
        var fields = [String:CJ]()
        for key in ["payload", "summary", "review", "evidence"] { fields[key] = row.removeValue(forKey:key) }
        fields["map"] = map
        guard !fields.isEmpty else { throw ComponentAdapterError.denied }
        let pin = try appleReviewPin(.object(row))
        let expiry = min(Date.now.addingTimeInterval(300), serviceView?.grant.expiresAt ?? .distantFuture)
        context.appleReviews[id] = AppleReview(fields: fields, expires: expiry, pin: pin, serviceView: serviceView)
    }

    func appleReview(_ row: CJ, id: UUID) -> CJ {
        guard AppleReview.isPrivate(row), let review = context.appleReviews[id],
              review.expires > .now, review.validSource(in: self), review.pin == (try? appleReviewPin(row)),
              var fields = row.objectValue else { return row }
        if row["status"] == .string("waiting") {
            fields.merge(review.fields) { old,_ in old }
        } else if row["status"] == .string("ok") {
            fields["evidence"] = review.fields["evidence"]
        }
        return .object(fields)
    }

    /// Card access is narrower than approval access. Approval on a second
    /// Mac never copies the result to that approver. Reuse the same live pin
    /// as the gateway and require the latest, unarchived, completed turn.
    func mapCard(task: UUID, device: UUID) -> CJ? {
        guard let run = runs.first(where: { $0.id == task }), run.status == .completed,
              runs.last(where: { $0.chatID == run.chatID })?.id == run.id,
              let chat = app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              let input = chat.messages.last(where: { $0.role == .user }), run.matches(input)
        else { return nil }
        for (id,row) in agentReceipts(task).reversed() {
            guard row["device"] == .id(device), row["status"] == .string("ok"), row["apple"] == .bool(true),
                  row["project"]?.uuid == chat.projectID, let key = row["binding"]?.uuid,
                  let binding = try? activeBinding(key), binding.area == chat.areaID,
                  let target = row["executionDevice"]?.uuid, let op = row["operation"]?.stringValue,
                  ["search","geocode","route"].contains(op),
                  let settings = components.settings[key],
                  (try? AppleSourceGrant(settings:settings,binding:binding,profile:MapControl.profile,
                                         operation:op,cloud:false,target:target,state:self)) != nil,
                  let review = context.appleReviews[id], review.expires > .now,
                  review.pin == (try? appleReviewPin(row)), let data = review.fields["map"],
                  MapProjection(operation: op, data: data) != nil else { continue }
            return .object(["data":data,"operation":.string(op),"device":.id(target),
                            "task":.id(task),"ttl":.int(max(0,Int(review.expires.timeIntervalSinceNow)))])
        }
        return nil
    }

    // Older Gmail approvals persisted the pending message and its preview.
    // Only retire human View requests, even when the same account has chat
    // work in flight. Completed and uncertain receipts must stay terminal.
    var interruptedGmailReviews: [UUID] {
        let gmail = Set((bindings ?? []).filter { $0.kind == .connector && $0.entry == "gmail" }.map(\.id))
        return components.receipts.compactMap { key,row in
            guard row["source"] == .string("view"),
                  row["status"] == .string("waiting") || row["status"] == .string("dispatching"),
                  row["gmailView"] == .bool(true) || row["binding"]?.uuid.map(gmail.contains) == true
            else { return nil }
            return key
        }
    }

    mutating func pruneAppleReviews(restarting: Bool = false, expiring: UUID? = nil) {
        if restarting {
            for key in interruptedGmailReviews {
                guard var fields = components.receipts[key]?.objectValue else { continue }
                for name in ["payload","summary","review","evidence","resultDigest"] { fields[name] = nil }
                fields["gmailView"] = .bool(true)
                components.receipts[key] = .object(fields)
            }
        }
        let keys = restarting ? Array(components.receipts.keys) : Array(context.appleReviews.keys)
        for key in keys {
            guard let row = components.receipts[key], AppleReview.isPrivate(row),
                  var fields = row.objectValue else {
                context.appleReviews[key] = nil
                continue
            }
            let waiting = row["status"] == .string("waiting")
            let evidence = row["status"] == .string("ok") && row["source"] == .string("agent")
            if !restarting, expiring != key, waiting || evidence,
               let review = context.appleReviews[key], review.expires > .now, review.validSource(in: self),
               review.pin == (try? appleReviewPin(row)) { continue }
            context.appleReviews[key] = nil
            if restarting && row["status"] == .string("dispatching") {
                fields["status"] = .string("unknown")
                components.receipts[key] = .object(fields)
            } else if waiting {
                fields["status"] = .string("denied")
                components.receipts[key] = .object(fields)
                if let task = row["task"]?.uuid, let i = runs.firstIndex(where:{ $0.id == task && !$0.status.isTerminal }) {
                    transitionRun(at:i,to:.cancelled)
                    runs[i].updatedAt = .now
                    runs[i].error = "Component approval expired. Start a new request."
                    discardChatAttachments(for:task)
                }
            }
        }
    }
}

extension AppleFailure {
    /// Protocol-compatible terminal states plus a narrow reason code. Partial
    /// delivery requires the same manual reconciliation as an unknown result.
    var receiptStatus: String {
        switch self {
        case .unknown, .partial: "unknown"
        case .cancelled: "cancelled"
        default: "failed"
        }
    }

    var response: CJ { .object(["status":.string(receiptStatus), "appleFailure":.string(rawValue)]) }
}

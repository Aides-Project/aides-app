import AidesCore
import Foundation
import Vapor

/// The deciding client receives status only. The original page may collect a
/// response once from memory. An interruption can lose data but never replays it.
struct PageDecisionResult: Sendable {
    let data: CJ
    let device: UUID
    let expires: Date
    var privateDigest: CJ?
    var serviceView: ServiceDisplayUse?

    func matches(_ receipt: CJ) throws -> Bool {
        guard (receipt["serviceView"] == .bool(true)) == (serviceView != nil) else { return false }
        if serviceView != nil || receipt["driveView"] == .bool(true) || receipt["gmailView"] == .bool(true) {
            return privateDigest == .string(LocalImport.digest(try JSONEncoder.sortedComponent(data)))
        }
        return receipt["resultDigest"] == .string(try TaskBasis.fingerprint(data))
    }

    static func scheduleExpiry(_ id: UUID, in store: StateStore<ServerState>) {
        Task { [weak store] in
            guard let expiry = await store?.snapshot().context.pageResults[id]?.expires else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) } catch { return }
            guard let store, let item = await store.snapshot().context.pageResults[id], item.expires <= .now else { return }
            try? await store.update { state in
                if let current = state.context.pageResults[id], current.expires <= .now {
                    state.context.pageResults[id] = nil
                }
            }
        }
    }
}

extension ServerState {
    func pageGrant(_ page: ComponentBinding, _ binding: ComponentBinding) throws -> String {
        guard let workspaceID, let package = installed?[page.component],
              let settings = components.settings[binding.id] else { throw Abort(.conflict) }
        return try TaskBasis.fingerprint([
            workspaceID.uuidString, devices?.host?.uuidString ?? "",
            components.areaEpochs?[page.area]?.uuidString ?? "", package.generation?.uuidString ?? "",
            package.manifest.version, package.digest ?? "", TaskBasis.fingerprint(page),
            TaskBasis.fingerprint(components.settings[page.id]), TaskBasis.fingerprint(binding),
            agentGrant(binding, settings)
        ])
    }

    /// A page can be bound to multiple projects. Never infer which one the user
    /// opened from the binding, or promote an unscoped receipt to a project.
    func requirePageProject(_ page: ComponentBinding, payload: CJ) throws {
        guard let value = payload["project"] else {
            guard page.projects.isEmpty else { throw Abort(.forbidden) }
            return
        }
        guard let project = value.uuid, value == .id(project),
              page.projects.isEmpty || page.projects.contains(project) else { throw Abort(.forbidden) }
        _ = try chatArea(page.area, projectID: project)
    }

    func pageReceipt(_ key: UUID, payload: CJ, device: UUID) throws -> CJ {
        try requirePairedDevice(device)
        let page = try activeBinding(payload.identifier("binding"))
        try requirePageProject(page, payload: payload)
        let binding = try pageConnector(page)
        guard let row = components.receipts[key], let origin = row["device"]?.uuid,
              row["page"]?.uuid == page.id, row["pageGeneration"]?.uuid == page.generation,
              row["pageVersion"] == .int(page.version), row["pageVersion"] == payload["version"],
              row["binding"]?.uuid == binding.id, row["generation"]?.uuid == binding.generation,
              row["version"] == .int(binding.version), row["source"] == .string(page.kind.rawValue),
              row["project"] == payload["project"],
              row["area"] == .id(page.area), row["area"] == payload["area"] else { throw Abort(.conflict) }
        try requirePairedDevice(origin)
        if let pin = row["pageGrant"] {
            guard pin == .string(try pageGrant(page, binding)) else { throw Abort(.conflict) }
        } else if origin != device { throw Abort(.conflict) }
        if row["apple"] == .bool(true) {
            guard let workspaceID, payload["workspaceID"] == .id(workspaceID),
                  let target = row["executionDevice"]?.uuid else {
                throw Abort(.conflict)
            }
            try requirePairedDevice(target)
        }
        return appleReview(row,id:key)
    }

    func reviewPage(_ key: UUID, payload: CJ, device: UUID) throws -> CJ {
        let row = try pageReceipt(key, payload:payload, device:device)
        guard row["status"] == .string("waiting"), let time = row["timestamp"]?.intValue,
              Date().timeIntervalSince1970 < Double(time)+300,
              let original = row["payload"] ?? modelApproval(key,device:device),
              original["project"] == row["project"], original["area"] == row["area"],
              original["binding"] == row["page"], original["requestID"] == .id(key),
              row["digest"] == .string(try TaskBasis.fingerprint(original)),
              let summary = row["summary"] ?? context.modelApprovals[key]?.summary,
              let detail = row["review"] ?? context.modelApprovals[key]?.review else { throw Abort(.conflict) }
        if row["chatGesture"] != nil {
            guard let origin = row["device"]?.uuid else { throw Abort(.conflict) }
            try checkChatGesture(original, device: origin, request: key)
        }
        try SelectionSourceGrant.check(original,in:self)
        let digest = try TaskBasis.fingerprint([device.uuidString, key.uuidString, TaskBasis.fingerprint(row)])
        return .object(["status":.string("waiting"),"summary":summary,"review":detail,
                        "reviewDigest":.string(digest),"originDevice":row["device"] ?? .null,
                        "executionDevice":row["executionDevice"] ?? .null])
    }

    mutating func keepPageResult(_ result: CJ, id: UUID, serviceView: ServiceDisplayUse? = nil) {
        if let serviceView {
            offerKnowledgeFavorite(result, id: id, display: serviceView)
            offerComparisonExport(result, id: id, display: serviceView)
            if let origin = components.receipts[id]?["device"], origin == components.receipts[id]?["approver"] {
                offerServiceLinks(result, id: id, display: serviceView, until: serviceView.grant.expiresAt)
                offerMetImage(result, id: id, display: serviceView, until: serviceView.grant.expiresAt)
                offerBloggerTile(result, id: id, display: serviceView)
            }
        }
        guard let row = components.receipts[id], row["status"] == .string("ok"),
              row["page"] != nil, let origin = row["device"]?.uuid, let actor = row["approver"]?.uuid,
              actor != origin, let bytes = try? JSONEncoder.sortedComponent(result), bytes.count <= 1 << 20,
              (try? requirePairedDevice(origin)) != nil, (try? requirePairedDevice(actor)) != nil else { return }
        context.pageResults = context.pageResults.filter { $0.value.expires > .now }
        guard context.pageResults.count < 16 else { return }
        guard (row["serviceView"] == .bool(true)) == (serviceView != nil) else { return }
        if let serviceView, !serviceView.validResult(result, in: self) { return }
        let ephemeral = serviceView != nil || row["driveView"] == .bool(true) || row["gmailView"] == .bool(true)
        let digest = ephemeral ? CJ.string(LocalImport.digest(bytes)) : nil
        let expiry = min(Date.now.addingTimeInterval(300), serviceView?.pageDeadline(result) ?? .distantFuture)
        guard expiry > .now else { return }
        context.pageResults[id] = PageDecisionResult(data: result, device: origin, expires: expiry,
                                                     privateDigest: digest, serviceView: serviceView)
    }
}

extension AidesService {
    func pickupPageResult(_ key: UUID, payload: CJ, device: UUID) async throws -> CJ {
        let initial = await store.snapshot()
        let receipt = try initial.pageReceipt(key,payload:payload,device:device)
        guard receipt["device"]?.uuid == device, let status = receipt["status"] else { throw Abort(.forbidden) }
        guard status == .string("ok"), initial.context.pageResults[key] != nil else {
            if let reason = receipt["appleFailure"] { return .object(["status":status,"appleFailure":reason]) }
            return .object(["status":status])
        }
        let response: CJ = try await store.update { state in
            let latest = try state.pageReceipt(key,payload:payload,device:device)
            guard latest == receipt, let actor = latest["approver"]?.uuid else { throw Abort(.conflict) }
            try state.requirePairedDevice(actor)
            guard let result = state.context.pageResults.removeValue(forKey:key),
                  result.device == device, result.expires > .now, result.serviceView?.validResult(result.data, in: state) != false,
                  try result.matches(latest)
            else { return .object(["status":status]) }
            if let offer = state.context.contactOffers[key] {
                guard offer.origin == device else { throw Abort(.forbidden) }
                try offer.check(in: state)
                state.context.contactOffers[key]?.delivered = true
            }
            if let display = result.serviceView {
                state.offerServiceLinks(result.data, id: key, display: display, until: result.expires)
                state.offerMetImage(result.data, id: key, display: display, until: result.expires)
                state.offerBloggerTile(result.data, id: key, display: display)
            }
            if let offer = state.context.contactOffers[key], offer.target == nil {
                return .object(["status":status, "data":result.data, "cardHandoff":.bool(true)])
            }
            return .object(["status":status,"data":result.data])
        }
        if receipt["operation"] == .string("queue"), response["data"]?["source"] == .string("blogger") {
            BloggerTile.scheduleExpiry(key, in: store)
        }
        return response
    }
}

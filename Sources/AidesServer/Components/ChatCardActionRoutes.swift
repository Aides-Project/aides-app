import AidesCore
import Foundation
import Vapor

func registerChatCardActionRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.on(.POST, "chat", ":task", "cards", ":id", "action", body: .collect(maxSize: "2kb")) { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let task = request.parameters.get("task", as: UUID.self),
              let bytes = request.body.data,
              let body = try? ComponentJSONDocument.decode(Data(bytes.readableBytesView), path: "action",
                                                            maxDepth: 1, unsignedNumberKeys: ["index"])
        else { throw Abort(.badRequest) }
        let result: CJ
        do {
            result = try await service.chatCardAction(task: task, card: id(request), body: body, device: device)
        } catch {
            _ = try await service.authenticatedDevice(request)
            throw Abort(.conflict, reason: "Component action unavailable.")
        }
        _ = try await service.authenticatedDevice(request)
        return try json(result)
    }
}

extension AidesService {
    func chatCardAction(task: UUID, card: UUID, body: CJ, device: UUID) async throws -> CJ {
        let conflict = ComponentAdapterError.conflict
        let phase = try body.field("phase")
        let key = try body.identifier("requestID")
        let deciding = phase == "confirm" || phase == "deny"
        try body.fields(deciding ? "phase requestID index reviewDigest" : "phase requestID index", "action")
        guard deciding || phase == "review" || phase == "receipt",
              !deciding || body["reviewDigest"]?.stringValue != nil,
              let index = body["index"]?.intValue, (0..<ChatCardProjection.maxRows).contains(index)
        else { throw conflict }
        let gesture = CJ.object(["task": .id(task), "card": .id(card), "index": .int(index)])
        let state = await store.snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        _ = try gateway.policy.page(device, in: state)
        if let prior = state.components.receipts[key] {
            guard prior["chatGesture"] == gesture else { throw conflict }
            if !deciding || prior["status"] != .string("waiting") {
                return try state.chatCardOutcome(key, gesture: gesture, device: device)
            }
        } else if phase != "review" { throw conflict }
        let edit = try ChatCardEdit(in: state, device: device, gesture: gesture, request: key)
        if deciding {
            guard let prior = state.components.receipts[key], prior["payload"] == edit.payload,
                  prior["device"] == .id(device), let digest = body["reviewDigest"] else { throw conflict }
            var decision: [String:CJ] = [
                "action": .string("approve"), "approval": .id(key), "allow": .bool(phase == "confirm"),
                "reviewDigest": digest, "binding": .id(edit.page.id), "area": .id(edit.page.area),
                "version": .int(edit.page.version), "presentationVersion": .int(4),
                "hostCapabilities": HostCapability.advertisement
            ]
            decision["project"] = edit.payload["project"]
            _ = try await invokePage(.object(decision), device: device)
        } else {
            guard let settings = state.components.settings[edit.connector.id] else { throw conflict }
            let invocation = ComponentInvocation(device: device, source: .page(edit.page), binding: edit.connector,
                payload: edit.payload, settings: settings, id: key, store: store, gateway: gateway, host: host,
                areaEpoch: state.components.areaEpochs?[edit.page.area])
            _ = try await invocation.dispatch()
        }
        return try await store.snapshot().chatCardOutcome(key, gesture: gesture, device: device)
    }
}

extension ServerState {
    /// The card becomes stale after a successful edit. Only the matching,
    /// verified page receipt can answer a subsequent status check.
    fileprivate func chatCardOutcome(_ key: UUID, gesture: CJ, device: UUID) throws -> CJ {
        let denied = ComponentAdapterError.denied
        _ = try Policy().page(device, in: self)
        guard let receipt = components.receipts[key], receipt["chatGesture"] == gesture,
              receipt["source"] == .string("view"), receipt["device"] == .id(device),
              let page = receipt["page"], let version = receipt["pageVersion"], let area = receipt["area"],
              let time = receipt["timestamp"], let status = receipt["status"]?.stringValue else { throw denied }
        var fields = ["binding": page, "area": area, "version": version]
        fields["project"] = receipt["project"]
        let lookup = CJ.object(fields)
        _ = try pageReceipt(key, payload: lookup, device: device)
        if status == "waiting" {
            return try reviewPage(key, payload: lookup, device: device)
        }
        let verified = status == "ok" && receipt["resultDigest"] != nil
        let outcome = verified || status == "denied" || status == "failed" ? status : "unknown"
        return .object(["status": .string(outcome), "timestamp": time])
    }

    /// Re-evaluate the exact same View edit in the approval and mutation
    /// transactions, even when approved through the ordinary receipt UI.
    func checkChatGesture(_ payload: CJ, device: UUID, request: UUID) throws {
        guard let gesture = payload["chatGesture"] else { return }
        let prior = components.receipts[request]
        if prior?["status"] == .string("ok"), prior?["chatGesture"] == gesture,
           prior?["digest"] == .string(try TaskBasis.fingerprint(payload)) { return }
        let expected = try ChatCardEdit(in: self, device: device, gesture: gesture, request: request)
        guard expected.payload == payload else { throw ComponentAdapterError.denied }
        if prior == nil {
            let now = Date.now.timeIntervalSince1970
            guard !components.receipts.values.contains(where: { receipt in
                guard receipt["chatGesture"] == gesture else { return false }
                if receipt["status"] == .string("waiting") {
                    return now < Double(receipt["timestamp"]?.intValue ?? 0) + 300
                }
                return receipt["status"] == .string("dispatching") || receipt["status"] == .string("unknown")
            }) else { throw ComponentAdapterError.conflict }
        }
    }
}

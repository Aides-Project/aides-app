import AidesCore
import Foundation
import Vapor

/// The operation continues on its original task. No resume token, request
/// arguments or answers enter AppState, the model, or a component API.
actor ServiceApprovals {
    static let shared = ServiceApprovals()

    struct Address: Sendable {
        let store: StateStore<ServerState>
        let task: UUID
        let device: UUID

        init(_ store: StateStore<ServerState>, task: UUID, device: UUID) {
            self.store = store
            self.task = task
            self.device = device
        }
        fileprivate var key: Key { Key(store: ObjectIdentifier(store), task: task) }
    }

    fileprivate struct Key: Hashable {
        let store: ObjectIdentifier
        let task: UUID
    }

    struct Decision: Sendable {
        let device: UUID
        let choice: String?
    }

    private struct Pending {
        let origin: UUID
        let nonce = UUID()
        let prompt: ServiceApprovalPrompt
        let check: @Sendable () async throws -> Void
        let channel: AsyncStream<Decision>.Continuation
    }
    private var pending = [Key:Pending]()

    func invalidate(_ store: StateStore<ServerState>, device: UUID) async {
        let state = await store.snapshot()
        for (key, item) in pending where key.store == ObjectIdentifier(store) {
            let receipt = state.components.receipts[item.prompt.operationID]
            if item.origin == device || receipt?["approver"]?.uuid == device ||
                receipt?["serviceApprovers"]?.list.contains(.id(device)) == true ||
                receipt?["executionDevice"]?.uuid == device {
                pending.removeValue(forKey: key)?.channel.finish()
            }
        }
    }

    func invalidate(_ store: StateStore<ServerState>, operations: Set<UUID>) {
        for (key, item) in pending where key.store == ObjectIdentifier(store) && operations.contains(item.prompt.operationID) {
            pending.removeValue(forKey: key)?.channel.finish()
        }
    }

    private func expire(_ key: Key, nonce: UUID) {
        guard pending[key]?.nonce == nonce else { return }
        pending.removeValue(forKey: key)?.channel.finish()
    }

    func ask(_ prompt: ServiceApprovalPrompt, at address: Address,
             check: @escaping @Sendable () async throws -> Void) async throws -> Decision? {
        try await check()
        let privateReview = await address.store.snapshot().components.receipts[prompt.operationID]?["mail"] == .bool(true)
        try await address.store.snapshot().requirePairedDevice(address.device)
        try Task.checkCancellation()
        let key = address.key
        guard pending[key] == nil, prompt.expiresAt > Date.now else { throw ComponentAdapterError.denied }
        let (answers, channel) = AsyncStream<Decision>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let item = Pending(origin: address.device, prompt: prompt, check: check, channel: channel)
        pending[key] = item
        let timeout = Task { [weak self, nonce = item.nonce, deadline = prompt.expiresAt] in
            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) }
            catch { return }
            await self?.expire(key, nonce:nonce)
        }
        // Register before rechecking. A detached Area, expired grant or
        // replaced installation must also release an unanswered provider form
        // when no client polls for its status.
        let monitor = Task { [weak self, nonce = item.nonce] in
            guard privateReview else { return }
            await address.store.observingWrites { writes in
                var events = writes.makeAsyncIterator()
                repeat {
                    guard !Task.isCancelled else { return }
                    guard let deadline = await address.store.snapshot().context.mail[address.task]?.deadline,
                          deadline > .now else { break }
                } while await events.next() != nil
            }
            await self?.expire(key,nonce:nonce)
        }
        defer {
            monitor.cancel()
            timeout.cancel()
            channel.finish()
            if pending[key]?.nonce == item.nonce { pending[key] = nil }
        }
        for await answer in answers {
            try Task.checkCancellation()
            try await check()
            let snapshot = await address.store.snapshot()
            try snapshot.requirePairedDevice(address.device)
            try snapshot.requirePairedDevice(answer.device)
            guard prompt.expiresAt > Date.now else { throw ComponentAdapterError.denied }
            return answer
        }
        return nil
    }

    private func current(at address: Address) async -> Pending? {
        let key = address.key
        guard let item = pending[key] else { return nil }
        let valid = (try? await item.check()) != nil
        let state = await address.store.snapshot()
        guard pending[key]?.nonce == item.nonce, !Task.isCancelled else { return nil }
        guard valid, item.prompt.expiresAt > Date.now,
              (try? state.requirePairedDevice(item.origin)) != nil else {
            pending.removeValue(forKey: key)?.channel.finish()
            return nil
        }
        // A revoked observer must not be able to consume a valid prompt.
        guard (try? state.requirePairedDevice(address.device)) != nil else { return nil }
        return item
    }

    func prompt(at address: Address) async -> ServiceApprovalPrompt? {
        await current(at: address)?.prompt
    }

    func answer(_ answer: ServiceApprovalAnswer, at address: Address) async throws {
        guard let item = await current(at:address), item.prompt.id == answer.id,
              item.prompt.operationID == answer.operationID,
              answer.choice == nil || item.prompt.choices.contains(where:{ $0.id == answer.choice }),
              pending[address.key]?.nonce == item.nonce else { throw Abort(.conflict) }
        pending[address.key] = nil
        defer { item.channel.finish() }
        let decision = Decision(device:address.device,choice:answer.choice)
        guard case .enqueued = item.channel.yield(decision) else { throw Abort(.conflict) }
    }
}

func registerServiceApprovals(_ api: RoutesBuilder, service: AidesService) {
    api.get("tasks", ":id", "service-approval") { req in
        let device = try await service.authenticatedDevice(req)
        let address = try ServiceApprovals.Address(service.store,task:id(req),device:device)
        let prompt = await ServiceApprovals.shared.prompt(at:address)
        let summary = req.query[String.self, at:"pending"] == "1"
        let requested = req.query[UUID.self, at:"promptID"]
        var result = ServiceApprovalState(prompt:nil)
        if let prompt {
            let state = await service.store.snapshot()
            guard let receipt = state.components.receipts[prompt.operationID],
                  receipt["task"]?.uuid == address.task, receipt["status"] == .string("dispatching")
            else { return try json(ServiceApprovalState(prompt:nil)) }
            if !summary && (requested == prompt.id || (requested == nil && receipt["device"]?.uuid == device)) {
                result = ServiceApprovalState(prompt:prompt)
            }
            result.promptID = prompt.id
            result.operationID = prompt.operationID
            result.originDevice = receipt["device"]?.uuid
            result.executionDevice = receipt["executionDevice"]?.uuid
            result.approver = receipt["approver"]?.uuid
        }
        _ = try await service.authenticatedDevice(req)
        return try json(result)
    }
    api.on(.POST,"tasks",":id","service-approval",body:.collect(maxSize:"2kb")) { req in
        let device = try await service.authenticatedDevice(req)
        let address = try ServiceApprovals.Address(service.store,task:id(req),device:device)
        guard let body = req.body.data,
              let value = try? ComponentJSONDocument.decode(Data(body.readableBytesView),path:"answer"),
              let fields = value.objectValue, Set(fields.keys).isSubset(of:["operationID","id","choice"]) else {
            throw Abort(.badRequest)
        }
        try await ServiceApprovals.shared.answer(decode(ServiceApprovalAnswer.self,req),at:address)
        return try json(ServiceApprovalState(prompt:nil))
    }
}

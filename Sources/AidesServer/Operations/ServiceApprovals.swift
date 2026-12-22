import AidesCore
import Foundation
import Vapor

/// The operation continues on its original task. No resume token, request
/// arguments or answers enter AppState, the model, or a component API.
actor ServiceApprovals {
    static let shared = ServiceApprovals()

    struct Address: Hashable, Sendable {
        let store: ObjectIdentifier
        let task: UUID
        let device: UUID

        init(_ store: StateStore<ServerState>, task: UUID, device: UUID) {
            self.store = ObjectIdentifier(store)
            self.task = task
            self.device = device
        }
    }

    private struct Pending {
        let prompt: ServiceApprovalPrompt
        let check: @Sendable () async throws -> Void
        let channel: AsyncStream<String>.Continuation
    }
    private var pending = [Address:Pending]()

    func ask(_ prompt: ServiceApprovalPrompt, at address: Address,
             check: @escaping @Sendable () async throws -> Void) async throws -> String? {
        try await check()
        try Task.checkCancellation()
        guard pending[address] == nil, prompt.expiresAt > Date.now else { throw ComponentAdapterError.denied }
        let (answers, channel) = AsyncStream<String>.makeStream(bufferingPolicy:.bufferingOldest(1))
        pending[address] = Pending(prompt:prompt,check:check,channel:channel)
        defer {
            channel.finish()
            if pending[address]?.prompt.id == prompt.id { pending[address] = nil }
        }
        for await answer in answers {
            try Task.checkCancellation()
            try await check()
            guard prompt.expiresAt > Date.now else { throw ComponentAdapterError.denied }
            return answer
        }
        return nil
    }

    func prompt(at address: Address) async -> ServiceApprovalPrompt? {
        guard let item = pending[address] else { return nil }
        let valid = (try? await item.check()) != nil
        guard pending[address]?.prompt.id == item.prompt.id else { return nil }
        guard valid, item.prompt.expiresAt > Date.now else {
            pending.removeValue(forKey:address)?.channel.finish()
            return nil
        }
        return item.prompt
    }

    func answer(_ answer: ServiceApprovalAnswer, at address: Address) async throws {
        guard let prompt = await prompt(at:address), prompt.id == answer.id,
              prompt.operationID == answer.operationID,
              answer.choice == nil || prompt.choices.contains(where:{ $0.id == answer.choice }),
              let item = pending.removeValue(forKey:address) else { throw Abort(.conflict) }
        defer { item.channel.finish() }
        if let choice = answer.choice {
            guard case .enqueued = item.channel.yield(choice) else { throw Abort(.conflict) }
        }
    }
}

func registerServiceApprovals(_ api: RoutesBuilder, service: AidesService) {
    api.get("tasks", ":id", "service-approval") { req in
        let device = try await service.authenticatedDevice(req)
        let address = try ServiceApprovals.Address(service.store,task:id(req),device:device)
        let prompt = await ServiceApprovals.shared.prompt(at:address)
        _ = try await service.authenticatedDevice(req)
        return try json(ServiceApprovalState(prompt:prompt))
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

import AidesCore
import Foundation

/// Dictionary Services returns presentation-only content. The model may
/// learn that the lookup ran, never the matched term or definition.
enum DictionaryChat {
    static let profile = "apple.dictionary"
    static let notice = CJ.object(["status": .string(
        "Lookup completed. System dictionary results are for local display only. Do not infer the result. Label any independent explanation as AI-generated."
    )])

    static func matches(_ execution: CJ?) -> Bool {
        AppleHost.matches(execution) && execution?["profile"]?["id"] == .string(profile)
    }

    static func permits(_ declaration: ChatSummaryDeclaration) -> Bool {
        let fields = Set(declaration.fields)
        return declaration.mode == "temporary" && declaration.layout == "text" &&
            declaration.action == nil && declaration.operation == "lookup" &&
            fields.isSubset(of: ["source", "term", "found", "definition", "truncated"]) &&
            fields.isSuperset(of: ["source", "definition"])
    }

    static func validate(_ result: CJ) throws {
        guard result.objectValue?.count == 5, result["source"] == .string("system"),
              let term = result["term"]?.stringValue, (1...256).contains(term.utf16.count),
              let definition = result["definition"]?.stringValue, definition.utf16.count <= 8192,
              result["found"] == .bool(!definition.isEmpty), result["truncated"]?.boolValue != nil
        else { throw ComponentAdapterError.invalid }
    }

    /// Bind a display to this host-authorized call, without fingerprinting
    /// any dictionary content in the ordinary trace.
    static func location(binding: ComponentBinding, key: String) throws -> SourceLocation {
        let digest = try TaskBasis.fingerprint([profile, key])
        return SourceLocation(binding.id, version: binding.version, position: "operation/lookup/-1/" + digest)
    }
}

extension ComponentInvocation {
    /// This is the only path from the raw agent lookup to a card. Store
    /// the minimal projection in the live attempt, never in an agent receipt.
    func stageDictionaryResult(_ result: CJ, host: AppleHost?) async throws -> CJ {
        guard case .agent(let request) = source, let attempt = request.attemptID, device == request.deviceID,
              let host, host.invocation.id == id, host.invocation.device == device,
              host.invocation.binding.id == binding.id, host.invocation.payload == payload,
              host.route.profile == DictionaryChat.profile, host.route.operation == "lookup",
              let key = payload["actionKey"]?.stringValue else { throw ComponentAdapterError.denied }
        try DictionaryChat.validate(result)
        let task = request.taskID
        let location = try DictionaryChat.location(binding: binding, key: key)
        let staged = try await store.update { state -> UUID in
            _ = try gateway.policy.scope(for: request, in: state)
            guard state.context.requests[task]?.attemptID == attempt else { throw ComponentAdapterError.denied }
            let card = try ChatCardRecord(state: state, request: request, source: location, operation: "lookup",
                result: result, partial: false, dictionaryActionKey: key)
            var items = state.context.pendingChatCards[task] ?? []
            items.removeAll { $0.attempt != attempt || $0.source == location }
            guard items.count < 18 else { throw ComponentAdapterError.limit }
            items.append(card)
            state.context.pendingChatCards[task] = items
            return card.card.id
        }
        // A stalled attempt (e.g. waiting on another operation's approval)
        // must not retain a pending definition indefinitely.
        Task { [weak store] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let store, await store.snapshot().context.pendingChatCards[task]?.contains(where: {
                $0.card.id == staged
            }) == true else { return }
            try? await store.update { state in
                state.context.pendingChatCards[task]?.removeAll { $0.card.id == staged }
            }
        }
        return DictionaryChat.notice
    }
}

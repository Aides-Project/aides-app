import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// Sensitive actions need a confirmed Agent receipt. Its private evidence
    /// disappears in transitionRun, so retain only the allowed projection.
    private func reviewedCard(_ row: CJ, id: UUID, request: ContextRequest,
                              sources: Set<SourceLocation>) throws -> ChatCardRecord {
        let denied = ComponentAdapterError.denied
        guard row["status"] == .string("ok"), row["device"]?.uuid == request.deviceID,
              row["requestDigest"]?.text == (try actionStamp(request)),
              let key = row["binding"]?.uuid, let name = row["operation"]?.stringValue,
              let value = row["evidence"], let time = row["timestamp"]?.intValue,
              let basis = request.basis else { throw denied }
        let binding = try activeBinding(key)
        guard binding.generation == row["generation"]?.uuid, binding.version == row["version"]?.intValue,
              let package = installed?[binding.component], let op = try ComponentContextRead.available(
                binding, package: package, state: self, basis: basis, offset: 0
              ).first(where: { $0.id == name }) else { throw denied }
        let digest = try TaskBasis.fingerprint(value)
        if row["mail"] == .bool(true) {
            guard context.mail[request.taskID]?.evidence[id] == value else { throw denied }
        } else if row["resultDigest"] != .string(digest) { throw denied }
        let location = SourceLocation(key, version: binding.version,
            position: "operation/" + name + "/" + String(op.revision ?? -1) + "/" + digest)
        guard sources.contains(location) else { throw denied }
        let reviewers = [row["approver"]?.uuid, row["executionDevice"]?.uuid].compactMap { $0 } +
            (row["serviceApprovers"]?.list.compactMap { $0.uuid } ?? [])
        let result = try basis.target.provider.isLocal ? AgentProjection.localResult(value) : AgentProjection.publicResult(value)
        return try ChatCardRecord(state: self, request: request, source: location, operation: name,
            result: result, partial: false, receipt: id, reviewers: reviewers,
            now: Date(timeIntervalSince1970: Double(time)))
    }

    /// Called before the terminal transition in the same transaction that
    /// commits the reply. The trace is the fitted host trace, not model text.
    mutating func prepareChatCards(task: UUID, trace: ContextTrace) -> [MessageBlock] {
        guard ChatProjection.available else { return [] }
        let locations = trace.sources.filter { $0.kind == .reference && $0.location.position.hasPrefix("operation/") }
            .map(\.location)
        guard !locations.isEmpty || context.requests[task]?.selection?.analysisConnector != nil,
              let request = context.requests[task], request.taskID == task,
              (try? Policy().scope(for: request, in: self)) != nil else { return [] }
        // The human selected this display independently of the model trace.
        // Persist only an opaque locator. Even a later replay must re-read
        // the authorized widget through its original native operation.
        let live: [MessageBlock]
        if let locator = readingLocator(task: task), (try? selectedAnalysisWidget(request)) != nil {
            live = [.componentChat(locator)]
        } else { live = [] }
        guard !locations.isEmpty else { return live }
        let sources = Set(locations)
        var candidates = context.pendingChatCards[task] ?? []
        for (id,row) in agentReceipts(task) where row["status"] == .string("ok") {
            if let card = try? reviewedCard(row, id: id, request: request, sources: sources) {
                candidates.append(card)
            }
        }
        var accepted = [ChatCardRecord]()
        for location in locations {
            guard accepted.count + live.count < 8, !accepted.contains(where: { $0.source == location }),
                  let record = candidates.last(where: { $0.source == location && $0.attempt == request.attemptID }),
                  (context.mail[task] == nil || record.expires != nil && record.receipt != nil),
                  (try? record.verify(in: self, request: request, device: request.deviceID)) != nil else { continue }
            accepted.append(record)
        }
        guard !accepted.isEmpty else { return live }
        context.chatCards[task] = accepted
        return live + accepted.compactMap { $0.expires == nil ? MessageBlock.componentChat($0.card.id) : nil }
    }

    func checkedChatCard(task: UUID, id: UUID, device: UUID) throws -> ChatCardRecord {
        let denied = Abort(.notFound, reason: "Component result unavailable.")
        guard ChatProjection.available,
              let row = context.chatCards[task]?.first(where: { $0.card.id == id && $0.task == task }),
              let request = context.requests[task], request.taskID == task,
              let run = runs.first(where: { $0.id == task && $0.status == .completed }),
              run.inputMessageID == request.origin, run.chatID == request.scope.chatID,
              let chat = app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
              chat.messages.contains(where: run.matches),
              let message = chat.messages.first(where: { $0.id == task && $0.role == .assistant }),
              row.expires != nil || message.presentation?.blocks.contains(where: { $0.componentChatID == id }) == true,
              (try? Policy().page(device, in: self)) != nil,
              (try? row.verify(in: self, request: request, device: device)) != nil else { throw denied }
        return row
    }

    func chatCard(task: UUID, id: UUID, device: UUID) throws -> ComponentChatCard {
        try checkedChatCard(task: task, id: id, device: device).card
    }

    func temporaryChatCardIDs(task: UUID, device: UUID) throws -> [UUID] {
        _ = try Policy().page(device, in: self)
        guard let request = context.requests[task], request.deviceID == device else { return [] }
        return (context.chatCards[task] ?? []).compactMap { row in
            guard row.expires != nil, (try? checkedChatCard(task: task, id: row.card.id, device: device)) != nil
            else { return nil }
            return row.card.id
        }
    }

    func projectChatCards(_ message: Message, device: UUID) -> Message {
        guard message.role == .assistant, message.privateReplyExpiry == nil else { return message }
        let presentation = message.presentation
        let original = presentation?.blocks ?? []
        guard context.chatCards[message.id] != nil || original.contains(where: { $0.kind == "component" }) else {
            return message
        }
        var blocks = [MessageBlock]()
        var seen = Set<UUID>()
        for block in original {
            guard block.kind == "component" else { blocks.append(block); continue }
            guard let id = block.componentChatID, seen.insert(id).inserted else { continue }
            if id == readingLocator(task: message.id) {
                guard ChatProjection.turnEnabled else { continue }
                guard (try? readingAuthority(task: message.id, id: id, device: device)) != nil else {
                    let zh = context.requests[message.id]?.componentLocale?.hasPrefix("zh") == true
                    blocks.append(.init(id: "unavailable-widget", kind: "fallback",
                                        fallback: zh ? "在读记录或访问权限已变更。" : "The reading record or its access changed."))
                    continue
                }
            } else if (try? checkedChatCard(task: message.id, id: id, device: device)) == nil { continue }
            blocks.append(.componentChat(id))
        }
        if context.mail[message.id] == nil {
            for id in (try? temporaryChatCardIDs(task: message.id, device: device)) ?? [] where seen.insert(id).inserted {
                if blocks.isEmpty {
                    blocks.append(.init(id: "reply", kind: "markdown", fallback: message.text, text: message.text))
                }
                blocks.append(.componentChat(id))
            }
        }
        var result = message
        result.presentation = blocks.isEmpty ? nil : .init(revision: presentation?.revision ?? 1, blocks: blocks)
        return result
    }

    mutating func pruneChatCards(now: Date = .now) {
        guard !context.chatCards.isEmpty else { return }
        for (task, cards) in context.chatCards {
            guard let request = context.requests[task] else { context.chatCards[task] = nil; continue }
            let active = cards.filter { card in
                guard let expiry = card.expires else { return true }
                return expiry > now && (try? card.verify(in: self, request: request, device: request.deviceID, now: now)) != nil
            }
            if active.count != cards.count { context.chatCards[task] = active.isEmpty ? nil : active }
        }
    }
}

extension StateStore where State == ServerState {
    /// No result data is captured by this task. Revocation can drop the rows
    /// earlier; expiry is still checked on every read, even if cleanup fails.
    func scheduleChatCardExpiry(_ task: UUID) {
        let deadlines = Set(snapshot().context.chatCards[task]?.compactMap(\.expires) ?? [])
        for deadline in deadlines {
            Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, min(300, deadline.timeIntervalSinceNow)))) }
                catch { return }
                guard let self, await self.snapshot().context.chatCards[task]?.contains(where: { $0.expires == deadline }) == true
                else { return }
                try? await self.update { state in
                    state.context.chatCards[task]?.removeAll { $0.expires == deadline }
                    if state.context.chatCards[task]?.isEmpty == true { state.context.chatCards[task] = nil }
                    state.context.replyRevision = nil
                    state.revise()
                }
            }
        }
    }
}

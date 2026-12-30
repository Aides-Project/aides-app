import AidesCore
import AidesExecution
import Foundation
import Synchronization

extension ContextTrace {
    // A standing instruction can leave an otherwise ordinary exchange
    // replayable locally. It does not replace the prerequisites of a copy.
    var tracksReplyCopies: Bool {
        !restricted || (localReplayRevision != nil && localMemory == nil && localHistory == nil &&
            !sources.isEmpty && sources.allSatisfy { $0.kind == .instruction })
    }
}

extension ServerState {
    // A shared word is not an attribution. Match a whole mixed identifier or
    // a substantive, verbatim clause. Never remove substrings from a message.
    private static func copiedValues(_ text: String, matching candidates: Set<String>? = nil) -> Set<String> {
        var result = Set<String>()
        let folded = text.lowercased()
        // Most unrelated paragraphs do not contain even a substring of
        // the short answer. Only whole matches below can create a link.
        if let candidates, candidates.count <= 4, !candidates.contains(where: { folded.contains($0) }) { return [] }
        if folded.utf8.contains(where: { (48...57).contains($0) }) {
            for part in folded.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_") })
            where (3...128).contains(part.utf8.count) && part.contains(where: \.isNumber) && part.contains(where: \.isLetter) {
                result.insert(String(part))
            }
        }
        for part in folded.split(whereSeparator: { $0.isNewline || ".,!?;:。，！？；：".contains($0) })
        where (16...512).contains(part.utf8.count) {
            let clause = part.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            if clause.count >= 6 && clause.unicodeScalars.allSatisfy(\.properties.isIdeographic) ||
                clause.count >= 16 && clause.split(whereSeparator: \.isWhitespace).count >= 3 {
                result.insert(clause)
            }
        }
        return result
    }

    // A literal copy in a short answer is a revocation dependency only.
    // The wording of a request cannot assert or cancel that dependency.
    // Check just the preceding fitted pair, and exempt independently supplied text.
    private static func repeatsLabel(_ answer: String, question: String, user: String, reply: String) -> Bool {
        guard answer.utf8.count <= 128 else { return false }
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).subtracting(CharacterSet(charactersIn: "_-"))
        let tail = answer.trimmingCharacters(in: edges)
        guard tail.utf8.count >= 3 else { return false }
        func boundary(_ c: Character?) -> Bool {
            guard let c else { return true }
            return c.unicodeScalars.first?.properties.isIdeographic == true ||
                !(c.isLetter || c.isNumber || c == "_" || c == "-")
        }
        func supplied(_ token: Substring) -> Bool {
            var start = question.startIndex
            while let hit = question.range(of: token, options: .literal, range: start..<question.endIndex) {
                // Test both edges in the original, including later occurrences.
                if boundary(question[..<hit.lowerBound].last), boundary(question[hit.upperBound...].first) { return true }
                start = hit.upperBound
            }
            return false
        }
        for source in [user, reply] where source.utf8.count <= 1024 {
            for part in source.split(whereSeparator: { $0.isNewline || ".,!?;:，。！？；：".contains($0) }) {
                let clause = part.trimmingCharacters(in: edges)
                let length = zip(tail.reversed(), clause.reversed()).prefix { $0.0 == $0.1 }.count
                let shared = tail.suffix(length)
                guard shared.count >= 2, shared.utf8.count >= 3 else { continue }
                // An ASCII or Latin-script suffix inside another word is not a copy.
                let ideographic = shared.first?.unicodeScalars.first?.properties.isIdeographic == true
                // A short shared ending is not an attribution. Either the
                // complete reply was copied or both non-overlapping spans
                // of a substantive source clause appear verbatim, in order.
                if ideographic {
                    if shared.count == tail.count {
                        guard clause == tail || clause.count - shared.count >= 2 else { continue }
                    } else {
                        let prefix = clause.dropLast(shared.count)
                        guard clause.count >= 6, prefix.count >= 2,
                              tail.dropLast(shared.count).contains(prefix) else { continue }
                    }
                }
                let word = shared.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                let token = ideographic ? shared : shared.suffix(word.count)
                guard token.count >= 2, token.utf8.count >= 3,
                      ideographic || (boundary(tail.dropLast(token.count).last) && boundary(clause.dropLast(token.count).last)),
                      !supplied(token) else { continue }
                return true
            }
        }
        return false
    }

    // Only actual final input counts. A user who supplies the value afresh
    // is an independent source. Follow the nearest retained pair per value;
    // a copy of a copy is checked through that pair at replay time.
    mutating func recordEchoes(of task: UUID, question: String, answer: String, history: [ModelMessage],
                               trace: inout ContextTrace) {
        guard var pin = context.requests[task] else { return }
        var pending = Self.copiedValues(answer)
        if !pending.isEmpty { pending.subtract(Self.copiedValues(question, matching: pending)) }
        var origins = [UUID]()
        for i in history.indices.dropFirst().reversed() where history[i].role == .assistant {
            if pending.isEmpty && i != history.count - 1 { break }
            let user = history[i-1], reply = history[i]
            guard user.role == .user, let id = reply.sourceMessageID, let parent = context.requests[id],
                  parent.origin == user.sourceMessageID, parent.scope.chatID == pin.scope.chatID else { continue }
            let count = pending.count
            pending.subtract(Self.copiedValues(user.text, matching: pending))
            if !pending.isEmpty { pending.subtract(Self.copiedValues(reply.text, matching: pending)) }
            if pending.count < count || (i == history.count - 1 &&
                Self.repeatsLabel(answer, question: question, user: user.text, reply: reply.text)) {
                origins.append(id)
                if origins.count > 8 { break }
            }
        }
        guard !origins.isEmpty else { return }
        guard let digest = echoDigest(for: pin, parents: origins) else {
            // A wide or unverifiable combination cannot be represented as
            // a smaller, individually revocable set of sources.
            trace.restricted = true
            trace.localReplayRevision = nil
            return
        }
        pin.echoOrigins = origins
        pin.echoDigest = digest
        context.requests[task] = pin
    }

    private func echoDigest(for pin: ContextRequest, parents: [UUID]) -> String? {
        guard (1...8).contains(parents.count) else { return nil }
        var key = pin.taskID.uuidString
        for id in parents {
            guard let parent = context.requests[id], parent.scope.chatID == pin.scope.chatID,
                  let trace = context.traces[id], trace.tracksReplyCopies,
                  let end = trace.completedAtRevision, end <= pin.historyEnd,
                  includesOriginal(parent.origin, through: pin.cutoff) else { return nil }
            key += "\(id):\(parent.origin):\(end)"
        }
        return LocalImport.digest(Data(key.utf8))
    }

    // Pre-link transcripts have no record of fitted parents. Never infer
    // permission from adjacency. When an original was excluded, withhold
    // an immediate, demonstrable repeat through the same visibility floor.
    // Compute once for the chat, without rewriting the ledger or past traces.
    func excludedLegacyCopies(in chat: Chat, omitting omitted: Set<UUID> = []) -> Set<UUID> {
        let changes = contextVisibility ?? [:]
        guard !changes.isEmpty || !omitted.isEmpty else { return [] }
        let rows = chat.messages
        var blocked = Set<UUID>()
        for i in rows.indices.dropFirst(2).dropLast() where rows[i].role == .user {
            let first = rows[i-2], previous = rows[i-1], answer = rows[i+1]
            guard first.role == .user, previous.role == .assistant, answer.role == .assistant,
                  omitted.contains(first.id) || changes[first.id] != nil || blocked.contains(previous.id),
                  let pin = context.requests[answer.id], pin.origin == rows[i].id,
                  pin.echoOrigins == nil, pin.echoDigest == nil, pin.scope.chatID == chat.id,
                  pin.basis?.recall?.excludesHistory != true,
                  omitted.contains(first.id) || !includesOriginal(first.id, through: pin.cutoff) || blocked.contains(previous.id),
                  context.requests[previous.id]?.origin == first.id,
                  let end = context.traces[previous.id]?.completedAtRevision, end <= pin.historyEnd,
                  Self.repeatsLabel(answer.text, question: rows[i].text, user: first.text, reply: previous.text)
            else { continue }
            blocked.insert(answer.id)
        }
        return blocked
    }

    /// Check a repeated ancestor only once during one immutable snapshot
    /// pass. Neither caller-specific omissions nor the ordered replay pass
    /// use this object. A failed walk never contributes partial successes.
    final class EchoPass: Sendable {
        private let state: ServerState
        private let messages: [Message]
        private let legacy: Set<UUID>
        private let verified = Mutex(Set<UUID>())

        init(_ state: ServerState, chat: Chat) {
            self.state = state
            messages = chat.messages
            legacy = state.excludedLegacyCopies(in: chat)
        }

        // Each call site binds the index only over the snapshot that built
        // it. In particular, a live side check or a new handoff must never
        // be wrapped in an earlier pass, even after a restore.
        func matches(_ live: ServerState, chat: Chat) -> Bool {
            state.workspaceID == live.workspaceID && state.app.revision == live.app.revision &&
                state.contextRevision == live.contextRevision && state.contextVisibility == live.contextVisibility &&
                state.context.requests.sharesRows(with: live.context.requests) &&
                state.context.traces.sharesRows(with: live.context.traces) &&
                (state.contextVisibility?.isEmpty != false || messages == chat.messages)
        }

        func permits(_ task: UUID) -> Bool {
            verified.withLock { passed in
                // Always validate the requested reply itself. Only stop at
                // previously validated parents of this exact snapshot.
                var seen = Set<UUID>()
                guard state.checkEcho(task, replayed: nil, legacy: legacy, passed: passed, seen: &seen)
                else { return false }
                passed.formUnion(seen)
                passed.insert(task)
                return true
            }
        }
    }

    // ChatHistory checks parents in its existing forward pass. An individual
    // workspace read has no pass to reuse, so walk only its sparse edges.
    func permitsEcho(_ task: UUID, replayed: [UUID: Int]? = nil, legacy: Set<UUID> = []) -> Bool {
        var seen = Set<UUID>()
        return checkEcho(task, replayed: replayed, legacy: legacy, passed: [], seen: &seen)
    }

    private func checkEcho(_ task: UUID, replayed: [UUID: Int]?, legacy: Set<UUID>,
                           passed: Set<UUID>, seen: inout Set<UUID>) -> Bool {
        guard !legacy.contains(task) else { return false }
        guard let pin = context.requests[task], pin.echoOrigins != nil || pin.echoDigest != nil else { return true }
        var queue = [pin]
        while let current = queue.popLast() {
            guard let parents = current.echoOrigins, let digest = current.echoDigest,
                  digest == echoDigest(for: current, parents: parents) else { return false }
            for id in parents {
                guard !legacy.contains(id) else { return false }
                if let replayed {
                    guard replayed[id] != nil else { return false }
                } else if !passed.contains(id), seen.insert(id).inserted, let prior = context.requests[id],
                          prior.echoOrigins != nil || prior.echoDigest != nil {
                    queue.append(prior)
                }
            }
        }
        return true
    }
}

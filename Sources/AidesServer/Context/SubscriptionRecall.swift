import AidesCore
import Foundation

/// A caller with lookup consent can replace low-value tail pairs with
/// earlier exchanges. Only the same conversation and recipient qualify.
/// Never populate the planner's searchable history or the local task graph.
struct SubscriptionRecall {
    // A test can observe a single host preparation without accessing text,
    // identifiers or the recipient. The release build has no observer.
    enum Stage: String, Sendable {
        case withinTail, consentOff, requestScope, selectionConflict, noGrant
        case questionSize, sensitive, negativeScope, notFollowUp, multipleIDs, weakSubject
        case named, numbered, inspected, discontinuity, textBudget, pairBudget, topicBoundary
        case ambiguousIDs, quotedHit, directHit, tooManyHits, noHit, singleNameHit
        case sharedName, tiedNames, uniqueExactHit, qualifiedRevision, anchors, linked, adjacentID
        case groupBudget, tailOnly, unreplayable, selected, interveningRule
        case decisionUpdate, interveningQuestion, staleRevision, uncertainRevision, proposalDependency
    }
    #if DEBUG
    @TaskLocal static var observe: (@Sendable (Stage, Int?) -> Void)?
    #endif

    @inline(__always)
    private static func emit(_ stage: Stage, _ position: Int? = nil) {
        #if DEBUG
        observe?(stage, position)
        #endif
    }

    let slots: Set<Int>
    let originals: Set<UUID>

    init?(request: ContextRequest, state: ServerState, chat: Chat, index: Int,
          turns: [[Message]], order: [UUID: Int], count: Int, runs: [UUID: Run]) {
        guard count == 6, turns.count > count else { Self.emit(.withinTail); return nil }
        guard request.selection?.lookup == true else { Self.emit(.consentOff); return nil }
        guard request.basisVersion == 1,
              let basis = request.basis, basis.target.provider == .chatGPT,
              basis.approvedCloud, !basis.blocksDiscovery, basis.recall?.excludesHistory == false,
              basis.attachmentDigest == nil, let grants = basis.workspaceRead,
              request.sensitiveReply == nil, request.projectWork == nil, request.handoffDigest == nil,
              request.editIntent == nil, request.queuedAfter == nil, request.steering.sequence == 0,
              !request.steering.noLookup, request.deviceTurn?.action == nil, request.deviceTurn?.target == nil,
              request.deviceTurn?.clarify != true, var choice = request.selection,
              choice.modelID == request.modelID, choice.connectionID == request.connectionID,
              choice.credentialRevision == request.credentialRevision,
              request.scope.workspaceID == state.workspaceID, chat.id == request.scope.chatID, chat.archivedAt == nil,
              (try? state.resolve(chat))?.path == request.scope.path,
              chat.messages.indices.contains(index), chat.messages[index].id == request.origin,
              chat.messages[index].role == .user, (try? state.requirePairedDevice(request.deviceID)) != nil
        else { Self.emit(.requestScope); return nil }
        choice.lookup = false
        guard choice.compatibleWithMessageOnly, choice.messageOnly != true else {
            Self.emit(.selectionConflict)
            return nil
        }
        guard let frozen = grants.frozen(for: MemoryWorkspaceAdapter()),
              frozen["chat/\(chat.id)"] != nil else { Self.emit(.noGrant); return nil }
        let question = chat.messages[index].text
        guard question.utf8.count <= 1024 else { Self.emit(.questionSize); return nil }
        guard CloudBoundary.classify(question) == .ordinary else { Self.emit(.sensitive); return nil }
        guard !TurnOmission.hasNegativeScope(question) else { Self.emit(.negativeScope); return nil }
        var checked = Set<Int>()
        guard let matches = Self.match(question, turns: turns, order: order, end: index, checked: &checked) else { return nil }
        guard matches.count <= count - 2 else { Self.emit(.groupBudget); return nil }
        guard let first = matches.min(), first < turns.count - count else { Self.emit(.tailOnly); return nil }
        // Do not silently bridge a gap, transfer an old answer to a different
        // topic, or fit only the proposal without the acceptance/withdrawal.
        // All matched pairs are evidence, including a match that would
        // independently fit in recent history. The intervening turns used
        // to infer a link need the same proof, even when not sent.
        let adapter = MemoryWorkspaceAdapter()
        for slot in matches.union(checked).sorted() {
            let user = turns[slot][0]
            guard let pos = order[user.id], let run = runs[user.id],
                  adapter.permitsRecall(run, in: chat, at: pos, state: state, request: request, frozen: frozen)
            else { Self.emit(.unreplayable, order[user.id]); return nil }
        }
        // Ordinary filler retains its own history rules. Forgetting a
        // saved note is not the same as excluding its chat message.
        var keep = matches
        for slot in turns.indices.suffix(count).reversed() where keep.count < count { keep.insert(slot) }
        Self.emit(.selected)
        slots = keep
        originals = Set(matches.flatMap { turns[$0].map(\.id) })
    }

    // First find the longest consecutive run of subject terms, then
    // require corroboration. Never fall back from a single precise hit to
    // a shorter shared suffix. Equally strong, inconsistent chains abstain.
    private static func namedSlots(_ candidates: [Int: String], question: String,
                                   subject: HistoryQuery, disposition: QualifiedSubject?,
                                   turns: [[Message]], order: [UUID: Int],
                                   checked: inout Set<Int>) -> Set<Int>? {
        guard (2...8).contains(candidates.count) else { emit(.singleNameHit); return nil }
        let keys = Set(subject.searchTerms)
        let words = HistoryQuery.orderedWords(question)
        let sources = candidates.mapValues(HistoryQuery.orderedWords)
        var best = 0
        var strongest = [[String]: Set<Int>]()
        for start in words.indices.dropLast() where keys.contains(words[start]) {
            for length in 2...min(12, words.count - start) {
                guard keys.contains(words[start + length - 1]) else { break }
                let span = words[start..<(start+length)]
                guard length >= best, subject.strongTopic(in: span) else { continue }
                let slots = Set(sources.compactMap { slot, tokens in
                    tokens.indices.contains(where: { tokens[$0...].starts(with: span) }) ? slot : nil
                })
                if slots.isEmpty { break }
                if length > best { strongest.removeAll(); best = length }
                strongest[Array(span)] = slots
            }
        }
        guard var winner = strongest.values.first else { emit(.sharedName); return nil }
        let labels = question.matches(of: /\b[A-Z][a-zA-Z]+(?: [A-Z][a-zA-Z]+)+\b/).compactMap { match -> String? in
            let title = match.output.lowercased().split(separator: " ").drop(while: { !keys.contains(String($0)) })
            return title.count >= 2 ? title.joined(separator: " ") : nil
        }
        let names = Set(labels)
        let tied = strongest.values.contains(where: { $0 != winner })
        if let label = names.first, names.count == 1,
           !tied || strongest[HistoryQuery.orderedWords(label)] != nil {
            // A shared property may be longer than a project name. Keep
            // only independently repeated pairs that cover both. A label
            // inside a longer name does not identify the requested owner.
            for slots in strongest.values { winner.formIntersection(slots) }
            winner = winner.filter { slot in
                guard let line = candidates[slot]?.lowercased(), let name = line.range(of: label),
                      !line[name.upperBound...].contains(label) else { return false }
                // A declaration of the state of a choice needs the user's
                // own voice, even when a report repeats the whole address.
                if line.contains(/\b(?:stands|remains unchanged|is (?:unchanged|withdrawn|revoked|cancelled))[.!]?$/) {
                    guard UserDecision.assertion(turns[slot][0].text) != nil,
                          line.contains(/^(?:(?:at|in|for) [^,;.!]+, )?(?:my|our) (?:decision|choice|selection)\b/) else { return false }
                }
                return line[..<name.lowerBound].contains(/(?:^|[.,!?;:]|\b(?:at|in|of|for|on|about|the))\s*$/) &&
                    line[name.upperBound...].contains(/^(?:$|[.,!?;:’']|\s+(?:i|we|is|was|has|had|will)\b|\s+(?:stands|remains unchanged)(?:[.!]|$))/)
            }
        } else if tied {
            emit(.tiedNames)
            return nil
        }
        if names.count == 1, let label = names.first,
           let subject = EnglishSubject(question, verifiedName: label) {
            winner = subject.bind(winner, candidates: candidates, turns: turns)
        }
        // A repeated predicate can lengthen a lexical hit past the end
        // of the property. Resolve the address from the question before
        // comparing statements, never from part of the selected value.
        let addressed = disposition ?? QualifiedSubject(personalQuestion: question)
        let address = addressed ?? (strongest.count == 1 ? strongest.keys.first.flatMap { QualifiedSubject($0, question: question) } : nil)
        if let addressed {
            winner = Set(candidates.compactMap { $0.value.contains(addressed.address) ? $0.key : nil })
        }
        if let address {
            guard let verified = address.slots(exact: winner, hits: candidates.keys, in: turns, order: order) else {
                emit(.uncertainRevision)
                return nil
            }
            // The earlier occurrence may establish the subject without
            // being a decision by this user. Keep it out of the request.
            if verified.count < 2, candidates.count == 2,
               let first = candidates.keys.min(), let last = candidates.keys.max(),
               last == first + 1, winner.contains(first), !verified.contains(first),
               TaskContext.adjacentResponse(turns[first][1], reply: turns[last][0]),
               address.independentChoice(turns[last][0].text, after: turns[first][0].text) {
                checked.insert(first)
                return [last]
            }
            winner = verified
        }
        guard let first = winner.min() else { emit(.uniqueExactHit); return nil }
        // A second direct hit may name the field and point at the exact
        // original user turn instead of restating the project. Do not use
        // an ordinal alone as the second proof, or choose between conflicting
        // candidate owners. The original still needs an independently matched
        // owner and a first-person decision on this field.
        let needsWitness = winner.count == 1

        // A reference need not repeat enough terms to rank as a topic hit.
        // Resolve it only against an independently verified user choice,
        // within the same gap-free suffix already inspected by match().
        let anchored = winner
        for i in (first + 1)..<turns.count where !anchored.contains(i) {
            let user = turns[i][0]
            guard let link = ChoiceReference(user.text), link.slot < i, anchored.contains(link.slot) else { continue }
            if needsWitness, link.implicit || candidates[i] == nil { emit(.uncertainRevision); return nil }
            guard let original = UserDecision.assertion(turns[link.slot][0].text),
                  link.addresses(original, chinese: address, english: names, question: question) else {
                // "That decision" cannot disambiguate two choices in a
                // turn. Withhold the old group instead of sending a stale
                // value or attaching an unproved revision to either one.
                if link.mayConcern(chinese: address, question: question) {
                    emit(.uncertainRevision, order[user.id])
                    return nil
                }
                continue
            }
            // Never count a filtered sequence as the original conversation.
            guard order[turns[0][0].id] == 0, order[user.id] == 2 * i,
                  order[turns[link.slot][0].id] == 2 * link.slot,
                  order[turns[link.slot][1].id] == 2 * link.slot + 1,
                  (0...86400).contains(user.createdAt.timeIntervalSince(turns[link.slot][1].createdAt))
            else { emit(.uncertainRevision); return nil }
            winner.insert(i)
            emit(.qualifiedRevision, order[user.id])
        }
        guard winner.count >= 2 else { emit(.uniqueExactHit); return nil }
        return winner
    }

    // A named event alone does not distinguish two properties. Require
    // both literal arguments, including any modifiers, before accepting a
    // separate possessive or an explicit change of topic. The nominal group
    // "my ... choice" identifies evidence independently of its truth value.
    private struct EnglishSubject {
        let owner: String
        let field: String

        init?(_ question: String, verifiedName: String) {
            let clause = question.prefix { !"?.!;\n".contains($0) }
            guard let parts = clause.wholeMatch(of:
                /what did (?:i|we) (?:(?:finally|personally|ultimately) )?(?:choose|select|pick|decide) for (?:the )?([a-z-]+(?: [a-z-]+){0,4}) (?:at|in|for) ([a-z-]+(?: [a-z-]+){1,5})/.ignoresCase()),
                  parts.2.lowercased() == verifiedName,
                  !parts.1.contains(/\b(?:and|or|at|for|in)\b/.ignoresCase()) else { return nil }
            owner = verifiedName
            field = parts.1.lowercased()
        }

        private func relationship(_ text: String) -> String? {
            guard let line = UserDecision.assertion(text), !line.contains(/[<>]/),
                  line.contains(owner), line.contains(field) else { return nil }
            let marked = line.replacingOccurrences(of: owner, with: "<owner>")
                .replacingOccurrences(of: field, with: "<field>")
            guard marked.filter({ $0 == "<" }).count == 2 else { return nil }
            return marked
        }

        private static func selection(_ line: String) -> Bool {
            line.wholeMatch(of: /(?:at|in|for) <owner>, (?:i|we) (?:chose|selected|picked) [\w-]+ for (?:the )?<field>[.!]?/) != nil
        }

        // Resolve both grammatical arguments before reading the predicate.
        // A second sentence may only qualify this same choice. Never infer
        // speaker identity from the presence of the two literal strings.
        private static func personalReference(_ line: String) -> Bool {
            let topic = line.replacing(/^(?:(?:at|in|for) <owner>,|(?:i|we) mean <owner>[.,])\s/, with: "")
            let clauses = topic.split(whereSeparator: { ".!;".contains($0) })
            guard let claim = clauses.first, clauses.count <= 2 else { return false }
            if clauses.count == 2 {
                guard clauses[1].wholeMatch(of:
                    /\s(?:nothing (?:is (?:selected|settled)|replaces it)(?: now| yet)?|no need to (?:choose|select|pick) again|leave it (?:undecided|open))/) != nil else { return false }
            }
            if claim.contains(/^for (?:the )?<field> (?:at|in|for) <owner>,\s/) {
                let predicate = claim.drop { $0 != "," }.dropFirst()
                return predicate.wholeMatch(of:
                    /\s(?:go with|drop|keep|withdraw|retain) what (?:i|we) (?:picked|chose|selected)(?: before| earlier)?(?: and leave it (?:open|undecided))?/) != nil
            }
            // The owner can end the statement or end its subject just
            // before the predicate. Never trim a longer project name.
            let subject = claim.replacing(/\s(?:at|in|for) <owner>(?=$|\s(?:is|stands|holds|applies|remains|still|no longer)\b)/, with: "")
            guard topic != line || subject != claim else { return false }
            if subject.wholeMatch(of:
                /(?:i|we) (?:keep|withdraw|cancel|revoke|retain) the <field> (?:selection|decision|choice)/) != nil { return true }
            let nominal = subject
                .replacing(/(?:my|our) (?:(?:original|previous|earlier|final) )?(?:<field> (?:choice|decision|selection)|(?:choice|decision|selection) of (?:the )?<field>)/, with: "<choice>")
                .replacing(/(?:the )?<field> (?:i|we) (?:picked|chose|selected)/, with: "<choice>")
            if nominal.hasPrefix("<choice> ") {
                return nominal.wholeMatch(of:
                    /<choice> (?:(?:still|no longer) )?(?:stands|holds|applies|remains unchanged|is (?:still )?(?:withdrawn|revoked|cancelled|valid|unchanged|good|off the table))/) != nil
            }
            return nominal.wholeMatch(of:
                /(?:(?:i|we|please) )?(?:keep|revoke|cancel|withdraw|retain|preserve|stick with|scrap) (?:<choice>|the existing <field>)/) != nil
        }

        func bind(_ matched: Set<Int>, candidates: [Int: String], turns: [[Message]]) -> Set<Int> {
            let pairs = candidates.compactMapValues(relationship)
            // Check authorship before ordering. A report earlier than the
            // first choice must neither become its anchor nor disable binding.
            let origins = pairs.compactMap { slot, statement in
                matched.contains(slot) && Self.selection(statement) ? slot : nil
            }
            guard let first = origins.min() else { return [] }
            // A strong lexical match proposes a witness. It does not
            // establish that the user, rather than a third party, chose it.
            var result: Set<Int> = [first]
            // A provisional choice can contextualize the immediately
            // following selection, but is never its own confirmation.
            if let earlier = pairs[first - 1], matched.contains(first - 1),
               earlier.contains(/^(?:at|in|for) <owner>, (?:i|we) tentatively\s/),
               Self.selection(earlier.replacingOccurrences(of: " tentatively ", with: " ")),
               TaskContext.adjacentResponse(turns[first - 1][1], reply: turns[first][0]) {
                result.insert(first - 1)
            }
            for (slot, line) in pairs where slot > first {
                guard (0...86400).contains(turns[slot][0].createdAt.timeIntervalSince(turns[first][1].createdAt)) else { continue }
                if line.wholeMatch(of: /(?:now )?(?:back|returning) to (?:the )?<field> (?:at|for|in) <owner>[.!]?/) != nil {
                    guard SubscriptionRecall.resumedChoice(after: slot, in: turns) else { return [] }
                    result.formUnion([slot, slot + 1])
                } else if Self.selection(line) || Self.personalReference(line) {
                    result.insert(slot)
                }
            }
            return result
        }
    }

    // A bare "that choice" has no address. Only attach it to an
    // immediately preceding, independently verified return to this
    // exact property. Both complete turns count against the same cap.
    private static func resumedChoice(after slot: Int, in turns: [[Message]]) -> Bool {
        guard turns.indices.contains(slot + 1),
              TaskContext.adjacentResponse(turns[slot][1], reply: turns[slot + 1][0]),
              let line = UserDecision.assertion(turns[slot + 1][0].text) else { return false }
        if line.wholeMatch(of: /[这那](?:项|个)?(?:决定|选择)(?:仍然|继续|已经|不再)?(?:有效|生效|失效|取消|作废|保留|不变)了?(?:[，,](?:暂时|先)?不(?:再)?选了?)?[。！]?/) != nil { return true }
        return line.wholeMatch(of: /(?:that|this) (?:decision|choice|selection) (?:(?:still|no longer) )?(?:stands|holds|applies|is (?:valid|cancelled|revoked|withdrawn|unchanged))[.!]?(?: nothing (?:is (?:selected|settled)|replaces it)(?: now| yet)?[.!]?)?/) != nil
    }

    /// A repeated address can change grammatical form. Recover the exact
    /// phrase from overlapping Han pairs, not from the assistant's answer.
    /// Require both the owner and field to be independently delimited.
    private struct QualifiedSubject {
        let name: String
        let field: String
        var address: String { name + "的" + field }

        // When the owner and property are separated by the act of choosing,
        // use the parsed parts only if the user explicitly revisits this
        // exact relationship. The original choice still has to pass slots().
        init?(dispositionOf scope: PersonalChoice, candidates: [Int: String], turns: [[Message]]) {
            guard !scope.english, !scope.hasContiguousAddress,
                  !candidates.values.contains(where: scope.reassignsOwner),
                  let last = candidates.keys.max(),
                  let statement = UserDecision.assertion(turns[last][0].text),
                  let owner = statement.range(of: scope.owner) else { return nil }
            name = scope.owner
            field = scope.property
            guard reference(before: String(statement[..<owner.lowerBound]),
                            after: statement[owner.upperBound...]) == .sameChoice else { return nil }
        }

        init?(personalQuestion question: String) {
            let clause = question.prefix { !"。！？?；;\n".contains($0) }
            guard let pair = clause.wholeMatch(of:
                /(?:我(?:们)?对)?(\p{Han}{2,16})的(\p{Han}{2,12}?)(?:最后|最终)(?:是)?(?:怎么|如何)?(?:定|选|决定)(?:的|了)?(?:是)?(?:什么|哪个|哪一个)?/),
                  !pair.1.contains(/[的和与或]/), !pair.2.contains(/[的和与或]/) else { return nil }
            name = String(pair.1)
            field = String(pair.2)
        }

        init?(_ span: [String], question: String) {
            guard question.contains(/我(?:们)?[^。！？?，,]{0,12}(?:选|定|决定)/),
                  let first = span.first?.first,
                  span.allSatisfy({ $0.count == 2 && $0.unicodeScalars.allSatisfy { $0.properties.isIdeographic } }) else { return nil }
            let text = String(first) + String(span.compactMap(\.last))
            let parts = text.split(separator: "的")
            guard parts.count == 2, parts.allSatisfy({ $0.count >= 2 }), !text.contains(/[和与或]/),
                  let range = question.range(of: text),
                  question[..<range.lowerBound].contains(/(?:^|[，,。！？?]|^我(?:们)?对|关于|(?:核对|确认|查看|查|回顾|问)(?:一下|一遍)?)\s*$/),
                  question[range.upperBound...].contains(/^\s*(?:$|[，,。！？?]|我|是|选|定|(?:最后|最终)(?:是|选|定))/) else { return nil }
            name = String(parts[0])
            field = String(parts[1])
        }

        // A complete, repeated subject is evidence even when the
        // predicate retracts a choice. Do not require an affirmative
        // value, or equate a shared prefix with a complete field name.
        private func endsField(_ suffix: Substring) -> Bool {
            if suffix.contains(/^(?:$|[，,。；;]|先|暂|最|选|定|用|为|是|改|已)/) { return true }
            if Self.decisionPredicate(suffix) { return true }
            let predicate = suffix.replacing(/^(?:不再|不|重新|仍然|仍|再)/, with: "")
            return predicate.contains(/^(?:取消|作废|撤销|撤回|收回|改|选|定)/) ||
                predicate.contains(/^(?:按(?:照)?|依照|照)[^，,。；;、]{1,32}(?:办|处理|执行|来|走)(?:$|[，,。；;])/)
        }

        // A bare noun can introduce a decision predicate, but is not
        // itself a word boundary (e.g. a document with a similar name).
        private static func decisionPredicate(_ suffix: Substring) -> Bool {
            suffix.contains(/^的?(?:原|新|最终|最新)?(?:决定|选择|调整|改动)(?:$|[，,。；;]|(?:我(?:们)?)?(?:现在|已(?:经)?|先|暂时)?(?:撤回|取消|撤销|作废|收回|改|定|选|是|为|(?:保持|维持)?不变(?:$|[，,。；;！!])))/)
        }

        // An attributed statement and a later first-hand choice can be
        // about exactly the same thing. Use the former only for a second
        // independently authorized address match. The latter must name its
        // own subject, field and final value, not adopt an earlier proposal.
        func independentChoice(_ text: String, after earlier: String) -> Bool {
            let prior = RecallPolicy.direct(earlier)
            guard let hit = prior.range(of: address), !prior[hit.upperBound...].contains(address),
                  prior[..<hit.lowerBound].contains(/(?:^|[，,。；;把将])\s*$/),
                  endsField(prior[hit.upperBound...]), let line = UserDecision.assertion(text),
                  line.hasPrefix(name), !line.dropFirst(name.count).contains(name) else { return false }
            let body = line.dropFirst(name.count)
            let action: Substring
            if body.hasPrefix("的" + field) {
                action = body.dropFirst(field.count + 1)
            } else {
                guard let property = body.range(of: field),
                      body[..<property.lowerBound].contains(/[，,。；;]这是$/),
                      Self.decisionPredicate(body[property.upperBound...]) else { return false }
                action = body[..<property.lowerBound]
            }
            guard let clause = action.split(whereSeparator: { "，,。；;".contains($0) }).first,
                  let decision = clause.wholeMatch(of:
                    /(?:我(?:本人|们)?)?(?:最终|最后)(?:选[定择]?|决定用|定[为成])([^的和与或、]{1,32})/) else { return false }
            return !decision.1.contains(/前者|后者|上次|之前|原来|第|这个|那个|照旧/)
        }

        // Resolve the grammatical subject independently of the outcome.
        // The same self-attributed choice may be the object of a verb, or
        // the topic of a predicate. Do not decide whether it is still valid.
        private enum Reference { case other, sameChoice, incomplete }

        private func reference(before: String, after: Substring) -> Reference {
            // The same attribute can be a topic, the object of a
            // disposition or a separate clause under an explicit owner.
            let direct = "的" + field
            let identified = before.wholeMatch(of: /我(?:们)?(?:说|指)的是/) != nil
            if identified, after.first == "，" || after.first == ",",
               after.dropFirst().hasPrefix(field) {
                let rest = after.dropFirst(1 + field.count)
                return rest.wholeMatch(of: /(?:按|依|照|沿用|保留|取消|撤销)原定(?:方案)?[。！]?/) != nil ? .sameChoice : .other
            }
            if after.hasPrefix(direct) {
                let tail = after.dropFirst(direct.count)
                if before.wholeMatch(of: /(?:关于|对于)/) != nil,
                   tail.contains(/^[，,]?我(?:们)?/),
                   tail.wholeMatch(of: /[，,]?我(?:们)?(?:还|仍然|暂时)?(?:没有|没|不|不再)?(?:打算|想|要)?(?:改(?:了)?主意|(?:沿用|保留|撤回|改变|放弃)(?:原来|之前|先前)的(?:决定|选择))了?(?:[，,](?:新)?方案(?:还没|未|待)定)?[。！]?/) != nil { return .sameChoice }
                if before.wholeMatch(of: /(?:先前|之前|原来|当时)(?:选|定)(?:定|下)的/) != nil,
                   tail.wholeMatch(of: /就?(?:这么办|照旧|作废|取消|保留|不变)吧?[。！]?/) != nil { return .sameChoice }
                if before.isEmpty, tail.wholeMatch(of: /这(?:件)?事(?:还|也)?(?:别|不)?(?:照|按|依)(?:上次|原来|以前)的办了?(?:[，,]先空着)?[。！]?/) != nil { return .sameChoice }
            }
            guard let actor = before.wholeMatch(of:
                /(我(?:们)?(?:现在|仍然|决定)?(?:撤回|撤销|取消|收回|保留|维持))?我(?:们)?(?:之前|先前|原先|当时)?(?:给|为)/),
                  let verb = after.prefixMatch(of: /(?:选[定择]?|定下|决定)的/) else { return .other }
            let phrase = after[verb.range.upperBound...]
            guard phrase.hasPrefix(field) else { return .other }
            let tail = phrase.dropFirst(field.count)
                .trimmingCharacters(in:CharacterSet(charactersIn:"。！!"))
            if actor.1 != nil {
                if tail.isEmpty { return .sameChoice }
                // In verb-first order the noun phrase is the object, not
                // a predicate. A longer property is not an ambiguous change
                // of its prefix. Still withhold a genuinely unfinished edit.
                return endsField(phrase.dropFirst(field.count)) ? .incomplete : .other
            }

            // Restrict to a single intransitive predicate. An extra noun,
            // addressee, assignment or condition is not evidence of this
            // user's decision. Preserve negation and uncertainty verbatim.
            guard tail.count <= 32, !tail.isEmpty else { return .incomplete }
            let predicate = tail.replacing(/^[，,]?(?:我(?:们)?)?/, with:"")
                .replacing(/^(?:现在|已经|仍然|之后|暂时|目前|继续|还是|依然|先|还|再|已|仍){0,3}/, with:"")
                .replacing(/^(?:不再|还没|尚未|没有|没|未|不)?(?:决定|确定|打算)?(?:是否|要不要|要|再|先)?/, with:"")
            guard predicate.wholeMatch(of:
                /(?:改(?:了主意)?|换|定|变|变动|更换|更改|改动|调整|算(?:数)?|生效|有效|失效|作废|取消|撤[回销]|保留|维持|照旧|不变)了?/) != nil else { return .incomplete }
            return .sameChoice
        }

        private func establishesChoice(_ statement: String) -> Bool {
            guard let match = statement.range(of:address),
                  !statement.contains(/暂定|待定|备选|建议|还没|未定|待我|等我|尚未|不确定|没选|不选|选项|可能|考虑|或者|还是/),
                  !statement.contains(/[和与或、]/) else { return false }
            let value = statement[match.upperBound...]
            return value.wholeMatch(of:
                /(?:我(?:们)?)?(?:最后|最终|正式|已经|已)?(?:选[择定]?|定[成为]|决定用|改[成为用])[\p{L}\p{N}]{1,24}[。！!]?/) != nil
        }

        func slots(exact: Set<Int>, hits: Dictionary<Int, String>.Keys, in turns: [[Message]], order: [UUID: Int]) -> Set<Int>? {
            var verified = Set<Int>()
            for i in hits.sorted() {
                let text = turns[i][0].text
                // A complete assertion about the validity of the prior
                // choice is not an instruction about using a transcript.
                // Do not discard a negation or normalize the sent text.
                if exact.contains(i), text.hasPrefix(address), let previous = verified.max(),
                   let original = UserDecision.assertion(turns[previous][0].text),
                   establishesChoice(original),
                   (0...86400).contains(turns[i][0].createdAt.timeIntervalSince(turns[previous][1].createdAt)),
                   text.dropFirst(address.count).wholeMatch(of:
                    /[，,]?(?:(?:原|此前的|上次的)(?:决定|选择)(?:还|仍然|不再|不)?算数了?|(?:用|不用)原方案(?:[，,](?:(?:不必|不用|无需)(?:重|再)选|(?:另|重)选前(?:暂时|先)?留空))?)[。！]?/) != nil {
                    verified.insert(i)
                    continue
                }
                // An addressed exclusion cannot be sent as a decision
                // or ignored while its predecessors are presented alone.
                if !verified.isEmpty, exact.contains(i), text.hasPrefix(address),
                   TurnOmission.hasNegativeScope(text) { return nil }
                guard let line = UserDecision.assertion(text) else { continue }
                guard let owner = line.range(of: name) else { continue }
                // A direct 把/将 instruction can omit the speaker. Require
                // the entire lead-in, so a reporter, owner modifier or
                // attribution before a comma cannot borrow that reading.
                let lead = line[..<owner.lowerBound].trimmingCharacters(in: .whitespaces)
                let directive = lead.wholeMatch(of: /(?:请)?(?:先|暂时)?[把将]/) != nil
                let personal = lead.wholeMatch(of: /我(?:们)?(?:想|要|决定|已经|已)?(?:先|暂时|暂|最初|原来)?(?:定|选|把|将|让|为|给)/) != nil
                // A stand-alone correction preamble modifies the following
                // declaration. It cannot erase an attribution or condition.
                let correction = lead.wholeMatch(of: /(?:我(?:们)?(?:要|想)?)?(?:修正|更正|改正)(?:一下)?[，,]/) != nil
                let after = line[owner.upperBound...]
                if lead.wholeMatch(of: /(?:现在|再|重新)?回到/) != nil,
                   after == "的" + field || after == "的" + field + "。" {
                    guard let previous = verified.max(),
                          let original = UserDecision.assertion(turns[previous][0].text),
                          establishesChoice(original),
                          (0...86400).contains(turns[i][0].createdAt.timeIntervalSince(turns[previous][1].createdAt)),
                          SubscriptionRecall.resumedChoice(after: i, in: turns) else { return nil }
                    verified.formUnion([i, i + 1])
                    continue
                }
                let link = reference(before:lead, after:after)
                if link == .incomplete { return nil }
                if link == .sameChoice {
                    guard let previous = verified.max(), exact.contains(previous),
                          let original = UserDecision.assertion(turns[previous][0].text),
                          establishesChoice(original),
                          (0...86400).contains(turns[i][0].createdAt.timeIntervalSince(turns[previous][1].createdAt))
                    else { return nil }
                    verified.insert(i)
                    emit(.qualifiedRevision, order[turns[i][0].id])
                    continue
                }
                guard lead.isEmpty || directive || personal || correction else { continue }
                guard !after.contains(name), !line.contains("、") else { return nil }
                if exact.contains(i), after.hasPrefix("的" + field) {
                    let end = after.dropFirst(field.count + 1)
                    if endsField(end) { verified.insert(i) }
                    continue
                }
                guard let previous = verified.max(), let property = after.range(of: field) else { continue }
                let before = after[..<property.lowerBound], end = after[property.upperBound...]
                // The same owner can govern an explicit field revision
                // even across intervening turns. Do not infer any link
                // from adjacency or include the intervening material.
                let qualified = before.wholeMatch(of: /(?:关于|有关|对|在)/) != nil
                let restated = before.wholeMatch(of: /(?:我(?:们)?)?(?:最后|最终|现在|已(?:经)?)?(?:选[择定]?|决定用|改[用为成])[^，,。；;的和与、或]{1,32}[，,。；;](?:这|那)?(?:是|作为|用于)?/) != nil
                guard qualified || restated else { continue }
                guard Self.decisionPredicate(end),
                      !end.contains(field), (0...86400).contains(turns[i][0].createdAt.timeIntervalSince(turns[previous][1].createdAt))
                else { return nil }
                verified.insert(i)
                emit(.qualifiedRevision)
            }
            return verified
        }
    }

    /// Maintaining and withdrawing a choice have the same dependency.
    /// The host checks the address, never substitutes a value or decides
    /// the outcome. Only the two original messages are attached.
    private struct ChoiceReference {
        let slot: Int
        private let subject: Substring
        private let chinese: Bool

        init?(_ text: String) {
            guard text.utf8.count <= 512,
                  text.contains("轮") || text.localizedCaseInsensitiveContains("turn") ||
                  text.localizedCaseInsensitiveContains("exchange") else { return nil }
            // The address and the personal disposition can be separate
            // clauses. A question alone, a quote or another participant's
            // comment is not a disposition. Consume both clauses in full.
            let clauses = text.split { ".?。？".contains($0) }
            if clauses.count == 2, text.last != "?", text.last != "？",
               let head = UserDecision.directStatement(String(clauses[0])),
               let action = UserDecision.directStatement(String(clauses[1])) {
                if let ref = head.wholeMatch(of:
                    /(?:(?:我们|咱们)(?:之前|先前)?(?:提到|说到|讨论)过?|关于|回到)第([0-9零一二两三四五六七八九十]+)轮的(\p{Han}{2,12})/),
                   let n = TurnOmission.ordinal(ref.1), n > 0,
                   action.wholeMatch(of: /我(?:现在|仍然)?(?:取消|撤销|保留|撤回|维持)(?:这|那)个(?:选择|决定)|(?:这|那)个(?:选择|决定)我(?:没|没有)(?:改|变)/) != nil {
                    slot = n - 1
                    subject = ref.2
                    chinese = true
                    return
                }
                if let ref = head.wholeMatch(of:
                    /(?:remember|regarding|about) (?:the |my )?([a-z-]+(?: [a-z-]+){0,5}) (?:from|in) (?:turn|exchange) ([0-9]{1,4})/),
                   let n = Int(ref.2), n > 0,
                   action.wholeMatch(of: /i (?:keep|withdraw|retract|cancel|revoke|am sticking with|take) (?:my|that|this) (?:decision|choice|selection)(?: back)?|my (?:decision|choice|selection) (?:stands|is unchanged)/) != nil {
                    slot = n - 1
                    subject = ref.1
                    chinese = false
                    return
                }
            }
            guard let line = UserDecision.directStatement(text) else { return nil }
            let body = line.last.map({ "。.!！".contains($0) }) == true ? line.dropLast() : line[...]
            if let ref = body.firstMatch(of: #/第\s*([0-9零一二两三四五六七八九十]+)\s*轮/#),
               let n = TurnOmission.ordinal(ref.1), n > 0 {
                let lead = body[..<ref.range.lowerBound]
                var rest = body[ref.range.upperBound...]
                if lead.isEmpty {
                    guard let action = rest.firstMatch(of: #/[，,]?(?:我(?:们)?)?(?:已(?:经)?|先|现在|仍然?|还是)?(?:(?:保持|维持)?不变|有效的?|不算了?|保留|撤回|取消|撤销|作废|收回)$/#) else { return nil }
                    rest = rest[..<action.range.lowerBound]
                } else {
                    guard lead.wholeMatch(of: #/(?:请|我(?:们)?)?(?:保持|维持|保留|撤回|取消|撤销|收回)(?:我(?:们)?在)?/#) != nil else { return nil }
                }
                if let qualifier = rest.prefixMatch(of: #/(?:我(?:们)?)?(?:选定|决定|定下|选择|定)的|关于|的/#) {
                    rest = rest[qualifier.range.upperBound...]
                }
                guard !rest.isEmpty else { return nil }
                slot = n - 1
                subject = rest
                chinese = true
            } else {
                let phrase: Substring
                if let op = body.prefixMatch(of: #/^(?:please |i |we )?(?:keep|retain|maintain|withdraw|retract|cancel|revoke) /#) {
                    phrase = body[op.range.upperBound...]
                } else if let op = body.firstMatch(of: #/ (?:stands|remains unchanged|no longer applies|is (?:still current|unchanged|withdrawn|revoked|cancelled))$/#) {
                    phrase = body[..<op.range.lowerBound]
                } else { return nil }
                guard let ref = phrase.firstMatch(of: #/ (?:from|in|on) (?:(?:turn|exchange) #?([0-9]+)|the ([a-z]+) (?:turn|exchange))\b/#),
                      let n = ref.1.flatMap({ Int($0) }) ?? ref.2.flatMap(TurnOmission.namedOrdinal), n > 0 else { return nil }
                let left = phrase[..<ref.range.lowerBound], right = phrase[ref.range.upperBound...]
                if right.isEmpty {
                    subject = left
                } else {
                    guard left.wholeMatch(of: #/(?:my|our|the) (?:decision|choice|selection)(?: (?:i|we) made)?/#) != nil,
                          let prep = right.prefixMatch(of: #/ (?:about|on|for|of) (?:the )?/#) else { return nil }
                    subject = right[prep.range.upperBound...]
                }
                slot = n - 1
                chinese = false
            }
        }

        var implicit: Bool {
            if chinese { return subject.wholeMatch(of: /的?(?:方案|选择|决定)/) != nil }
            return subject.wholeMatch(of: /(?:my|our|the) (?:decision|choice|selection)(?: (?:i|we) made)?/) != nil
        }

        private var englishField: Substring {
            guard let prefix = subject.prefixMatch(of: #/(?:my|our|the) /#) else { return subject }
            let item = subject[prefix.range.upperBound...]
            if let link = item.prefixMatch(of: #/(?:decision|choice|selection) (?:of|about|on|for) (?:the )?/#) {
                return item[link.range.upperBound...]
            }
            if let suffix = item.firstMatch(of: #/ (?:decision|choice|selection)$/#) {
                return item[..<suffix.range.lowerBound]
            }
            return subject
        }

        private func mentions(_ field: Substring, in question: String) -> Bool {
            let query = question.lowercased()
            guard !field.isEmpty, let mention = query.range(of: String(field)) else { return false }
            return query[..<mention.lowerBound].contains(/\b(?:for|of|about|on) (?:the )?$/) &&
                query[mention.upperBound...].contains(/^(?:$|[,.?]| (?:at|for|in|of) )/)
        }

        // A matching field can veto a stale answer even when the original
        // turn contains multiple choices and cannot authorize a new link.
        func mayConcern(chinese address: QualifiedSubject?, question: String) -> Bool {
            if implicit { return true }
            if !chinese { return mentions(englishField, in:question) }
            guard let address, subject.hasPrefix(address.field) else { return false }
            let rest = subject.dropFirst(address.field.count)
            return rest.isEmpty || rest.wholeMatch(of: /的?(?:方案|选择|决定)/) != nil
        }

        func addresses(_ source: String, chinese address: QualifiedSubject?, english names: Set<String>,
                       question: String) -> Bool {
            if chinese {
                guard let address, let target = source.range(of: address.address),
                      !source.contains(/[和与或、]/), mayConcern(chinese: address, question: question) else { return false }
                return source[target.upperBound...].wholeMatch(of:
                    /(?:我(?:们)?)?(?:最后|最终|暂时|暂|先|已(?:经)?)?(?:选[定择]?|定[成为]|决定用|改用)[^，,。；;！!的]{1,32}[。！!]?/) != nil
            }
            // A turn number alone cannot bind a shared property. Require
            // one first-person choice of the property asked about, in the
            // turn already matched to this exact owner.
            guard names.count == 1, let name = names.first,
                  let choice = source.firstMatch(of: #/\b(?:i|we) (?:chose|picked|selected|choose|decided on) [a-z-]+(?: [a-z-]+){0,3} for (?:the )?([a-z-]+(?: [a-z-]+){0,5})[.!]?$/#),
                  ["at ", "for ", "in "].contains(where: { source[..<choice.range.lowerBound] == $0 + name + ", " }),
                  !source.contains(/\b(?:or|and|but)\b/),
                  mentions(choice.1, in: question) else { return false }
            return implicit || subject == choice.1 || englishField == choice.1
        }
    }

    /// Only the user can connect the middle rule to both verified turns.
    /// Do not infer a relationship from proximity, assistant prose or an
    /// object mentioned only in a quote. Return the complete pair unchanged.
    private static func linksRule(_ index: Int, in turns: [[Message]], subject: HistoryQuery) -> Bool {
        let first = turns[index - 1], next = turns[index + 1], middle = turns[index]
        let text = middle[0].text
        guard TaskContext.adjacentResponse(first[1], reply: middle[0]),
              TaskContext.adjacentResponse(middle[1], reply: next[0]),
              !TaskContext.startsScope(text), RecallPolicy.direct(text) == text,
              !TurnOmission.hasNegativeScope(text), !text.contains(/\n|[;；]/),
              !HistoryQuery(text).hasIdentifier else { return false }
        // Compare content words and overlapping ideograph pairs, excluding
        // labels, punctuation, numbers and stop words. An unrelated object
        // at the start of the condition cannot be silently dropped.
        func content(_ text: String) -> Set<String> {
            Set(HistoryQuery(text).searchTerms.filter { word in
                (word.count >= 4 || word.first?.unicodeScalars.first?.properties.isIdeographic == true) &&
                    !word.contains(where: \.isNumber)
            })
        }
        let words = content(text)
        let left = content(RecallPolicy.direct(first[0].text))
        let right = content(RecallPolicy.direct(next[0].text))
        guard let leading = HistoryQuery.orderedWords(text).first(where: words.contains),
              left.contains(leading) || right.contains(leading),
              !words.isDisjoint(with: subject.searchTerms) else { return false }
        let a = words.intersection(left), b = words.intersection(right)
        return !a.isEmpty && !b.isEmpty && a.union(b).count >= 3 &&
            !a.symmetricDifference(b).isEmpty
    }

    /// A direct reference to a previous decision is different from an
    /// elliptical response to the last message. A short question need not
    /// replace that decision. It never becomes evidence by proximity.
    private enum UserDecision {
        static func assertion(_ text: String) -> String? {
            guard !TaskContext.startsScope(text) else { return nil }
            return directStatement(text)
        }

        // An imperative can end a task or dispose of one named decision.
        // Only ChoiceReference may defer this distinction to the proven
        // owner, field and absolute turn check. It grants no access itself.
        static func directStatement(_ text: String) -> String? {
            guard text.utf8.count <= 512, RecallPolicy.direct(text) == text,
                  !text.contains(where: { "?？\n".contains($0) }),
                  !TurnOmission.hasNegativeScope(text) else { return nil }
            let line = text.trimmingCharacters(in: .whitespaces).lowercased()
            // Quotation marks are checked above. A subject can itself be
            // a quote or an example. Reject attribution to a speaker or
            // introductory material, not an isolated noun inside a subject.
            guard !line.contains(/如果|假如|假设|要是|据说|转述|例如|举例|\b(?:if|unless|suppose|assuming|reportedly)\b/),
                  !line.contains(/(?:^|[.!,;]\s*)(?:quote|example|excerpt)\s*[:：]|\b(?:said|wrote|says|writes|quoted|reported)\b|原话|写道|提到过/) else { return nil }
            return line
        }

        static func commitment(_ text: String) -> Bool {
            guard let line = assertion(text) else { return false }
            return line.contains(/(?:^|[，,。.!！;；]\s*)(?:我(?:们)?(?:已(?:经)?|最终|现在)?(?:决定|选定|确定|选择|定下)|我(?:们)?的(?:最终)?(?:选择|决定)是)/) ||
                line.contains(/^(?:for [^.!?;:：\n]{1,96}?[,]? )?(?:(?:i|we)(?: have|['’]ve)? (?:decided|chose|choose|selected|settled on)\b|(?:my|our) (?:final )?(?:choice|decision) is\b)/)
        }

        /// Require both a change of intent and an unqualified backward
        /// reference. A replacement value alone, a cancellation for a
        /// named object or an assistant assertion cannot bind this edge.
        static func refersBack(_ text: String) -> Bool {
            guard let line = assertion(text), !HistoryQuery(text).hasIdentifier else { return false }
            let parts = line.split { "，,。.!！;；".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first else { return false }
            let prior = #"(?:之前|前面|先前|刚才|原来|上次|上一个)的?(?:决定|选择|决定事项)"#
            let previous = #"(?:(?:my|our|the) (?:previous|earlier|prior|last|original) |that )(?:decision|choice|selection)"#
            let undo = #"(?:撤回|撤销|取消|收回|废止)"#
            let retract = #"(?:withdraw|retract|revoke|cancel|discard|rescind)"#
            func reference(_ clause: String) -> Bool {
                clause.range(of: #"\A(?:(?:我(?:们)?|请)?\#(undo)\#(prior)|\#(prior)(?:已(?:经)?)?(?:作废|无效|取消)|(?:(?:i|we|please) )?\#(retract) \#(previous)|\#(previous) is (?:withdrawn|revoked|cancelled|void))\z"#, options:.regularExpression) != nil
            }
            if reference(first) { return true }
            guard first.wholeMatch(of: /(?:请)?(?:更正|修改|改|调整)(?:一下)?|correction|revision/) != nil ||
                    commitment(first) else { return false }
            return parts.dropFirst().contains(where:reference)
        }

        /// Do not forward the question. Check its pair under the same
        /// grant again so a hidden turn cannot connect two visible ones.
        static func question(_ text: String) -> Bool {
            let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard body.utf8.count <= 240, body.last == "?" || body.last == "？",
                  !body.dropLast().contains(where: { "。.!！?？;；\n".contains($0) }),
                  RecallPolicy.direct(body) == body, !HistoryQuery(body).hasIdentifier,
                  !TurnOmission.hasNegativeScope(body), !TaskContext.startsScope(body) else { return false }
            return !body.lowercased().contains(/另[一外]|别的|换个|决定|选择|改用|撤回|取消|\b(?:another|different|other|decision|choose|chose|choice|cancel|withdraw|instead)\b/)
        }
    }

    /// An exact identifier is an anchor, not a verdict. A request, a
    /// suggestion and the user's answer to it are different evidence.
    /// Match only a short continuation of the same numbered exchange.
    private struct DecisionThread {
        let phrases: Set<[String]>
        let repeated: Bool
        let identifiers: Set<String>
        let declarative: Bool

        init?(at i: Int, anchors: Set<Int>, turns: [[Message]], question: String) {
            let root = turns[i][0].text
            guard root.utf8.count <= 512, RecallPolicy.direct(root) == root,
                  !TaskContext.historical(question), !TaskContext.startsScope(root),
                  !TurnOmission.hasNegativeScope(root), !root.contains(/\n|[;；]/) else { return nil }
            declarative = UserDecision.assertion(root) != nil
            // A contiguous run of explicit rechecks on the same ID
            // does not sever the user's earlier assertion. If all four
            // slots are used, a later change vetoes that partial group.
            var first = i
            while anchors.contains(first - 1) {
                let previous = turns[first - 1][0].text
                guard RecallPolicy.direct(previous) == previous, !TaskContext.startsScope(previous),
                      !TurnOmission.hasNegativeScope(previous) else { break }
                first -= 1
                if UserDecision.assertion(previous) != nil { break }
            }
            repeated = first < i && UserDecision.assertion(turns[first][0].text) != nil
            guard declarative || repeated || root.last == "?" || root.last == "？" else { return nil }
            identifiers = HistoryQuery(root).identifiers
            phrases = Self.phrases(question).intersection(Self.phrases(root))
        }

        // The proposal is only a referent. A sole suggestion may be
        // accepted or rejected. A list cannot resolve a bare “that”.
        private func singleSuggestion(_ answer: String) -> Bool {
            answer.utf8.count <= 384 && RecallPolicy.direct(answer) == answer &&
                !answer.contains(/\n|[;；,，、]|[.!?。？！].+\S|\b(?:or|either|and)\b|或者|还是|以及/.ignoresCase()) &&
                HistoryQuery(answer).identifiers.isSubset(of: identifiers) &&
                answer.contains(/\b(?:i|we) (?:suggest|recommend|propose)\b|我(?:们)?(?:建议|推荐)/.ignoresCase())
        }

        // Require the same whole words in the question AND in the keyed
        // user turn. Preserve order. Three adjacent Han bigrams overlap.
        private static func phrases(_ text: String) -> Set<[String]> {
            let words = HistoryQuery.orderedWords(text)
            let content = Set(HistoryQuery(text).searchTerms)
            var found = Set<[String]>()
            for i in words.indices {
                let length = words[i].first?.isASCII == true ? 2 : 3
                guard i + length <= words.count else { continue }
                let span = words[i..<(i + length)]
                guard span.allSatisfy({ content.contains($0) && !$0.contains(where: \.isNumber) }) else { continue }
                found.insert(Array(span))
            }
            return found
        }

        // A new name in a follow-up can change the owner of the decision.
        // Never use the occurrence of a known noun in a longer unrelated
        // question to connect a later, otherwise unbound statement.
        private func continuesSubject(_ text: String) -> Bool {
            guard !phrases.isEmpty else { return false }
            let sentence = String(text.prefix { !"。.!！?？".contains($0) })
            if sentence.first?.unicodeScalars.first?.properties.isIdeographic == true {
                let parts = sentence.split { "，,".contains($0) }
                let topic = parts.count > 1 && parts[0].wholeMatch(of: /(?:我)?(?:再)?想(?:了)?想/) != nil ? parts[1] : sentence[...]
                return phrases.contains(Array(HistoryQuery.orderedWords(String(topic)).prefix(3)))
            }
            guard !sentence.dropFirst().contains(/\b[A-Z][a-z]+\b/) else { return false }
            let words = HistoryQuery.orderedWords(sentence)
            for i in words.indices.dropLast() where phrases.contains(Array(words[i...(i + 1)])) {
                // Do not match a subphrase attached to another purpose
                // or possessor. A question may put its predicate first.
                let left = words[..<i], right = words[(i + 2)...]
                guard !right.contains("for"), !right.contains("of") else { return false }
                if left.isEmpty || UserDecision.question(text) { return true }
                let leading = left.joined(separator:" ")
                return leading.contains(/^(?:the|this|our|my|i|we|drop|replace|switch|withdraw|retract)\b/) ||
                    leading.contains(/\bfor (?:the|this|our|my)$/)
            }
            return false
        }

        struct Link {
            let index: Int
            let citesProposal: Bool

            init(_ index: Int, citesProposal: Bool = false) {
                self.index = index
                self.citesProposal = citesProposal
            }
        }

        /// A bridge may establish continuity without being transmitted.
        /// A user reaction to its proposal, however, needs both originals.
        func response(after i: Int, from start: Int, turns: [[Message]]) -> Link? {
            guard start < i + 4 else { return nil }
            for j in start..<min(i + 4, turns.count) {
                let pair = turns[j], user = pair[0], text = user.text
                let elapsed = user.createdAt.timeIntervalSince(turns[i][1].createdAt)
                guard (0...86400).contains(elapsed), text.utf8.count <= 240, pair[1].text.utf8.count <= 768,
                      RecallPolicy.direct(text) == text, !HistoryQuery(text).hasIdentifier,
                      !TaskContext.startsScope(text), TurnOmission(text) == nil,
                      !text.contains(/\n|[;；]|\b(?:other|another|different|else|someone|their|his|her|theirs)\b|其他|另外|别的|他[的们]|她[的们]/.ignoresCase()),
                      !text.contains(/\b(?:for|of|by|to|from) [A-Z][a-z]+\b/) else { return nil }
                let same = continuesSubject(text)
                if UserDecision.question(text) {
                    guard same else { return nil }
                    continue
                }
                // A past cancellation with no object other than the choice
                // is evidence. No free-form operand or addressed exclusion
                // can pass this test. The current request's veto was checked
                // before any candidate, independently of this content.
                if repeated, Self.withdrawal(text.lowercased()) { return Link(j) }
                guard let line = UserDecision.assertion(text) else { return nil }
                if (Self.answersProposal(line) || DecisionResponse(text) != nil),
                   singleSuggestion(turns[j - 1][1].text) {
                    return Link(j, citesProposal:true)
                }
                guard declarative && !phrases.isEmpty || repeated || start > i + 1 else { return nil }
                // A short demonstrative binds only within the current
                // chain. Do not infer a change from an assistant claim.
                if Self.amendsPrior(line) || UserDecision.refersBack(text) { return Link(j) }
                guard same else { return nil }
                if UserDecision.commitment(text) || TaskContext.amendment(text) ||
                    line.contains(/\b(?:instead|replace|drop|switch|withdraw|retract)\b|改[成用为]|换[成用为]|还是|不算|作废|撤[销回]/) {
                    return Link(j)
                }
                guard !line.contains(/[。.!！].+\S/) else { return nil }
            }
            return nil
        }

        private static func answersProposal(_ text: String) -> Bool {
            text.wholeMatch(of: /(?:(?:(?:yes|no),?\s+)?(?:let['’]s (?:not )?go with|(?:i|we) (?:accept|reject|decline)) (?:that|it|this)(?: (?:one|proposal))?|(?:就)?按这(?:个|样)(?:办|做)|这(?:个)?(?:方案|建议)我(?:不)?(?:同意|接受))[.!。！]?/) != nil
        }

        private static func withdrawal(_ text: String) -> Bool {
            // A second clause may qualify the change, never establish
            // the reference on its own. Retain it verbatim or abstain.
            let clauses = text.split { "。.!！,，".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
            guard let head = clauses.first else { return false }
            guard head.wholeMatch(of: /(?:scratch|drop|withdraw|retract) (?:that|it)|(?:刚才|之前|原来)(?:那|这)个先?(?:不算|取消|作废)(?:了)?/) != nil else { return false }
            if clauses.count == 1 { return true }
            guard clauses.count == 2 else { return false }
            return clauses[1].wholeMatch(of: /(?:it(?:['’]s| is) )?(?:still )?(?:open|unsettled|undecided|pending)|(?:还|暂时)?(?:没|未)(?:有)?(?:定|决定|确定)/) != nil
        }

        private static func amendsPrior(_ text: String) -> Bool {
            withdrawal(text) || text.wholeMatch(of: /(?:(?:actually,?\s+)?make (?:it|that) [\p{L}\d-]+(?: [\p{L}\d-]+)?|(?:那|这次)?(?:就)?改[用成为][\p{L}\d]{1,12}吧?)[.!。！]?/) != nil
        }
    }

    /// Use only words supplied directly by the user. An assistant repeating a
    /// code, another identifier sharing its prefix, or a quotation cannot seed a chain.
    // The request, proposal, selection and any reversal form a single
    // evidence group. The caller rechecks both sides of every link under
    // the frozen grant, even for a turn that would also fit in the tail.
    private static func personalGroup(_ scope: PersonalChoice, candidates: [Int: String],
                                      turns: [[Message]], order: [UUID: Int]) -> Set<Int>? {
        var group = Set<Int>()
        var ambiguous = false
        for i in candidates.keys.sorted() {
            let first = turns[i][0]
            let role = scope.role(first.text, answer: turns[i][1].text)
            if scope.reassignsOwner(first.text) { return [] }
            if role == .unrelated { continue }
            if role == .uncertain {
                ambiguous = true
                continue
            }
            if group.contains(i) { continue }
            group.insert(i)
            emit(.anchors, order[first.id])
            var options = role == .alternatives
            var pending = options
            var comment = false
            for next in (i + 1)..<turns.count {
                let user = turns[next][0], answer = turns[next - 1][1]
                let raw = user.text
                if candidates[next] != nil { break }
                guard let line = UserDecision.directStatement(raw),
                      let reply = PersonalChoice.response(line, hasOptions: options) else {
                    // An adjacent disposition that cannot be attached is a
                    // reason to withhold the group, not a vote for its old value.
                    if scope.unresolvedDisposition(raw) { ambiguous = true }
                    break
                }
                guard TaskContext.adjacentResponse(answer, reply: user, allowingRollback: true),
                      !HistoryQuery(raw).hasIdentifier, group.count < 4 else { return [] }
                if reply == .comment {
                    guard pending, !comment else { return [] }
                    comment = true
                } else {
                    if reply == .revision {
                        guard !pending else { return [] }
                        options = false
                    }
                    pending = false
                }
                group.insert(next)
                emit(.linked, order[user.id])
            }
            if pending { return [] }
        }
        // A single verified declaration cannot be corroborated by
        // falling back to a lexical prefix of a longer, different name.
        // A contiguous Chinese address has its own complete address and
        // disposition checks in namedSlots, including numbered changes.
        if group.count < 2 {
            guard scope.hasContiguousAddress, !candidates.values.contains(where: scope.reassignsOwner) else { return [] }
            return nil
        }
        return ambiguous ? [] : group
    }

    private static func match(_ question: String, turns: [[Message]], order: [UUID: Int], end: Int,
                              checked: inout Set<Int>) -> Set<Int>? {
        let direct = RecallPolicy.direct(question)
        // A direct request to check one's own choice need not be a
        // question. Only the request itself can supply its subject.
        let verification = direct.prefixMatch(of:
            /^(?:please )?(?:check|verify|review|confirm) (?:my|our) (?:final|latest|current|last) (?:choice|selection|decision)\b/.ignoresCase()) != nil
        guard verification || TaskContext.asksCurrent(direct) || TaskContext.recalls(direct) ||
              TaskContext.historical(direct) || TaskContext.continues(direct) ||
              direct.contains(/[?？]/) else { emit(.notFollowUp); return nil }
        let topic = verification ? String(direct.prefix { !".!?;。！？；\n".contains($0) }) : direct
        let query = TaskContext.recentSubject(topic)
        let identifiers = query.identifiers
        guard identifiers.count <= 1 else { emit(.multipleIDs); return nil }
        let tokens = Set(query.searchTerms)
        guard !identifiers.isEmpty || query.strongTopic(in: tokens) else { emit(.weakSubject); return nil }
        emit(identifiers.isEmpty ? .named : .numbered)

        var expected = end
        var remaining = 256 * 1024
        var candidates = [Int: String]()
        let personal = identifiers.isEmpty ? PersonalChoice(topic) : nil
        var rollback: Int?
        var pendingBoundary: (change: Int, original: Int)?
        for i in turns.indices.reversed() {
            guard turns.count - i <= 256 else { emit(.pairBudget); break }
            let user = turns[i][0], answer = turns[i][1]
            guard order[user.id] == expected - 2, order[answer.id] == expected - 1 else {
                emit(.discontinuity, expected - 2)
                break
            }
            expected -= 2
            remaining -= user.text.utf8.count
            guard remaining >= 0, user.text.utf8.count <= 4096 else { emit(.textBudget, expected); break }
            emit(.inspected, expected)
            var terms = [String]()
            _ = query.score(user.text, matches: &terms)
            let hits = Set(terms).intersection(tokens)
            if identifiers.isEmpty ? query.strongTopic(in: hits) : identifiers.isSubset(of: hits) {
                let text = RecallPolicy.direct(user.text)
                var verified = [String]()
                _ = query.score(text, matches: &verified)
                if hits.isSubset(of: verified) {
                    let ids = HistoryQuery(text).identifiers
                    guard ids == identifiers else { emit(.ambiguousIDs, expected); return nil }
                    emit(.directHit, expected)
                    candidates[i] = text
                    if candidates.count > 8 { emit(.tooManyHits); return nil }
                } else { emit(.quotedHit, expected) }
            }
            if TaskContext.startsScope(user.text) {
                // Defer one fully anaphoric rollback, never an ordinary
                // cancellation or a new task. Its immediate predecessor
                // and the rest of the group must be proved below.
                if personal != nil, pendingBoundary == nil, rollback == nil,
                   let line = UserDecision.directStatement(user.text),
                   PersonalChoice.response(line, hasOptions: false) == .revision {
                    rollback = i
                    continue
                }
                // Do not treat "withdraw" as a general continuation. Inspect
                // back only as far as one explicitly referenced field choice.
                guard identifiers.isEmpty, pendingBoundary == nil, candidates[i] != nil,
                      let change = ChoiceReference(user.text), !change.implicit, change.slot < i
                else { emit(.topicBoundary, expected); break }
                pendingBoundary = (i, change.slot)
            }
            if pendingBoundary?.original == i { break }
        }
        guard !candidates.isEmpty else { emit(.noHit); return nil }
        let disposition = personal.flatMap {
            QualifiedSubject(dispositionOf: $0, candidates: candidates, turns: turns)
        }
        if pendingBoundary == nil, disposition == nil, let personal,
           let group = personalGroup(personal, candidates: candidates, turns: turns, order: order) {
            guard !group.isEmpty, rollback.map({ group.contains($0) && group.contains($0 - 1) }) ?? true else {
                emit(.uncertainRevision)
                return nil
            }
            guard group.count <= 4 else { emit(.groupBudget); return nil }
            return group
        }
        guard rollback == nil else { emit(.uncertainRevision); return nil }
        let anchors: Set<Int>
        if identifiers.isEmpty {
            guard let named = Self.namedSlots(candidates, question: topic, subject: query, disposition: disposition,
                                                turns: turns, order: order, checked: &checked) else { return nil }
            if let boundary = pendingBoundary {
                guard named.contains(boundary.original), named.contains(boundary.change) else {
                    emit(.uncertainRevision)
                    return nil
                }
            }
            anchors = named
        } else {
            anchors = Set(candidates.keys)
        }
        #if DEBUG
        for i in anchors { emit(.anchors, order[turns[i][0].id]) }
        #endif
        guard anchors.count <= 4 else { emit(.groupBudget); return nil }
        var matches = anchors
        for i in anchors.sorted() {
            let thread = identifiers.isEmpty ? nil :
                DecisionThread(at: i, anchors: anchors, turns: turns, question: direct)
            var active = !identifiers.isEmpty && UserDecision.commitment(turns[i][0].text)
            var j = i + 1
            while j < turns.count, !anchors.contains(j) {
                let continuation = thread?.response(after: i, from: j, turns: turns)
                var next = continuation?.index ?? j
                if continuation == nil, active, UserDecision.question(turns[j][0].text), j + 1 < turns.count,
                   !anchors.contains(j + 1), UserDecision.refersBack(turns[j + 1][0].text) {
                    next += 1
                }
                let user = turns[next][0]
                let text = user.text
                let previousDecision = continuation != nil || active && UserDecision.refersBack(text)
                if previousDecision {
                    let elapsed = user.createdAt.timeIntervalSince(turns[j - 1][1].createdAt)
                    guard (0...86400).contains(elapsed) else { emit(.staleRevision, order[user.id]); return nil }
                    for middle in j..<next {
                        checked.insert(middle)
                        if continuation?.citesProposal == true, middle == next - 1 {
                            matches.insert(middle)
                            emit(.proposalDependency, order[turns[middle][0].id])
                        } else {
                            emit(.interveningQuestion, order[turns[middle][0].id])
                        }
                    }
                    checked.formUnion([i, next])
                    emit(.decisionUpdate, order[user.id])
                } else {
                    // A question after a decision does not establish a new
                    // user decision, even if it mentions an assistant reply.
                    if active && text.contains(where: { "?？".contains($0) }) { break }
                    guard text.utf8.count <= 240, RecallPolicy.direct(text) == text,
                          DecisionResponse(text) != nil || TaskContext.amendment(text) else { break }
                    guard !HistoryQuery(text).hasIdentifier else { emit(.adjacentID, order[user.id]); return nil }
                }
                emit(.linked, order[user.id])
                matches.insert(next)
                if matches.count > 4 { emit(.groupBudget); return nil }
                active = previousDecision || UserDecision.commitment(text)
                j = next + 1
            }
            // Beyond the supported link, a clear back-reference can veto
            // stale evidence but cannot add messages. Stop at a new object
            // or another independent decision. Never scan beyond a break.
            while active, j < turns.count, !anchors.contains(j) {
                let user = turns[j][0]
                if HistoryQuery(user.text).hasIdentifier || TaskContext.startsScope(user.text) { break }
                if UserDecision.refersBack(user.text) {
                    emit(.uncertainRevision, order[user.id])
                    return nil
                }
                if UserDecision.commitment(user.text) { break }
                j += 1
            }
        }
        // A single intervening rule may complete an already bounded group.
        // Its grant is verified like every other older pair before selection.
        for i in anchors where anchors.contains(i + 2) && !matches.contains(i + 1) {
            guard Self.linksRule(i + 1, in: turns, subject: query) else { continue }
            guard matches.count < 4 else { emit(.groupBudget); return nil }
            matches.insert(i + 1)
            emit(.interveningRule, order[turns[i + 1][0].id])
        }
        return matches
    }
}

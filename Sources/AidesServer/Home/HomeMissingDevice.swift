import AidesCore
import Foundation

/// A short answer is offered only by the same value that saves its
/// recheckable conditions. A restart request carries no partial search.
enum HomeDevicePrompt: Equatable, Sendable {
    case lookup(Int, HomeOverviewQuery.DeviceRole, HomeSearchRestrictions, HomeOverviewAnchor?)
    case previous(HomeOverviewAnchor)
    case restart(HomeOverviewQuery.DeviceRole?)

    var index: Int? {
        if case .lookup(let index, _, _, _) = self { return index }
        return nil
    }

    var anchor: HomeOverviewAnchor? {
        if case .previous(let anchor) = self { return anchor }
        return nil
    }

    func message(chinese zh: Bool, turn: Int? = nil) -> String {
        switch self {
        case .restart(.origin):
            return zh ? "未能核实发起设备。请在原问题里用发起设备的完整名称替换设备描述。" :
                "I couldn’t verify the origin. In your question, replace the device description with the full name of the device you submitted from."
        case .restart(.target):
            return zh ? "未能核实目标设备。请在原问题里用目标设备的完整名称替换设备描述。" :
                "I couldn’t verify the target. In your question, replace the device description with the target device’s full name."
        case .restart:
            return zh ? "无法核实设备条件。请在同一条问题中注明任务、设备完整名称以及它是发起端还是目标端。" :
                "I couldn't verify the device filter. In one question, include the task, the full device name and whether it was the origin or target."
        case .previous(let group):
            if group.awaitingRole != nil {
                return zh ? "你指发起端还是目标设备？只需回复“发起端”或“目标设备”。" :
                    "Did you submit the tasks from that device or assign them to it? Reply “origin” or “target”."
            }
            return zh ? "要核对原清单中的哪台发起设备？请回复完整设备名。" :
                "Which device did you submit those tasks from? Reply with its full name."
        case .lookup(let index, let role, let restrictions, _):
            if let turn, index < turn {
                if role == .target {
                    return zh ? "还没确认目标设备。请回复完整设备名，我会保留其余条件。" :
                        "I couldn’t identify the target device. Reply with its full name to keep the other filters."
                }
                return zh ? "还没确认发起设备。请回复完整设备名，我会保留其余条件。" :
                    "I couldn’t identify the origin device. Reply with its full name to keep the other filters."
            }
            if role == .target {
                return zh ? "任务的目标设备是哪台？只需回复完整设备名，我会保留其余条件。" :
                    "Which device was assigned the work? Reply with its full name. I’ll keep the other filters."
            }
            if restrictions.states == [.queued] {
                return zh ? "这些排队任务从哪台设备发起？只需回复完整设备名。" :
                    "Which device did you submit the queued tasks from? Just reply with its full name."
            }
            return zh ? "从哪台设备发起？只需回复完整设备名，我会按刚才的条件重新查找。" :
                "Which device did you submit the work from? Reply with its full name."
        }
    }
}

/// A single hole in a user's request. The remaining filters have to
/// describe a valid, bounded query in their own right. No partially
/// understood query may be run to obtain candidates.
struct HomeMissingDevice {
    let role: HomeOverviewQuery.DeviceRole
    let base: HomeOverviewQuery
    var subset: HomeOverviewAnchor?

    func matches(_ prior: HomeSearchRestrictions?, in state: ServerState, caller: UUID) -> Bool {
        guard let prior else { return base.deviceRole == nil && base.assignedTarget == nil }
        return prior == HomeSearchRestrictions(query: base, selected: base.resolveDevice(in: state, caller: caller))
    }

    func waiting(for index: Int, in state: ServerState, caller: UUID) -> HomeOverviewPage {
        let saved = HomeSearchRestrictions(query: base, selected: base.resolveDevice(in: state, caller: caller))
        var page = HomeOverviewPage(.progress)
        page.devicePrompt = .lookup(index, role, saved, subset)
        page.deviceRole = role
        page.namedLookup = base.exact
        page.countOnly = base.countOnly
        page.restrictions = saved
        return page
    }

    /// A bare name inherits the requested role. An explicit answer
    /// must agree with it. A full alias can itself contain role words.
    func applying(_ answer: HomeOverviewQuery.Participant, reply: HomeTurnIntent? = nil,
                  in state: ServerState, caller: UUID) -> HomeOverviewQuery? {
        var result = base
        var supplied = base
        supplied.assignedTarget = nil
        supplied.deviceRole = role
        supplied.participant = answer
        guard let id = supplied.resolveDevice(in: state, caller: caller),
              (try? state.requirePairedDevice(id)) != nil else { return nil }
        if let reply {
            let hint = reply.request
            let raw = hint.subject.body.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let exact = state.homeOverviewDeviceName(id)?.localizedCaseInsensitiveCompare(raw) == .orderedSame
            if !exact {
                let explicitSource = hint.originVerb || hint.language.text.contains(/\b(?:source|origin)\b|来源|发起端/)
                if explicitSource && role != .origin { return nil }
                if let marked = reply.query.deviceRole, marked != role && !hint.localDevice { return nil }
                if hint.containsTargetRestriction && role != .target { return nil }
            }
        }
        switch role {
        case .origin:
            guard base.deviceRole == nil || base.deviceRole == .target else { return nil }
            if base.deviceRole == .target {
                guard let target = base.resolveDevice(in: state, caller: caller),
                      (try? state.requirePairedDevice(target)) != nil else { return nil }
                result.assignedTarget = target
            }
            result.deviceRole = .origin
            result.participant = answer
        case .target:
            guard base.assignedTarget == nil else { return nil }
            result.assignedTarget = id
            if result.deviceRole == nil { result.deviceRole = .target }
        case .execution: return nil
        }
        return result
    }

    /// Both asking for a role and applying the answer must be possible
    /// for the same saved search. Only replace the role the user chose.
    func choosing(_ device: HomeOverviewQuery.Participant, in state: ServerState, caller: UUID) -> HomeOverviewQuery? {
        guard base.focus == .progress, !base.replyCheck, base.deviceRole != .execution else { return nil }
        let retained = base.removing(role)
        return Self(role: role, base: retained).applying(device, in: state, caller: caller)
    }
}

extension ServerState {
    /// An explicit "of those" can only add one missing restriction.
    /// The same check runs when requesting and receiving a short answer.
    /// The caller must still prove unchanged membership during the scan.
    func homeSubsetDevice(in turn: HomeTurnIntent, anchor: HomeOverviewAnchor,
                          conversation: HomeAgentConversation, caller: UUID) -> HomeMissingDevice? {
        let intent = turn.request
        let query = turn.query
        guard let role = intent.unfilledRole, !intent.quoted, !intent.subject.ambiguous,
              intent.language.refersToList || intent.earlierPopulation,
              turn.writing == .none, !intent.language.unsupportedFilter,
              !intent.language.negatesStatus, !intent.asksForExternalProof, !intent.groupsByOrigin,
              intent.language.states.isEmpty, !query.recent, !query.replyCheck, !query.compare,
              query.positions.isEmpty, query.absolutePosition == nil, !query.currentPage,
              query.deviceRole == nil, query.assignedTarget == nil, !intent.originClause.blocked,
              !intent.invalidAssignment, !intent.language.exceptionsOnly, !query.retryAdvice,
              HomeListIntent.containsOnlyPredicates(intent.language.withoutListReferences),
              !anchor.cursor.exceptions,
              var base = originalHomeSearch(anchor.cursor, in: conversation, device: caller),
              base.focus == .progress, !base.replyCheck, base.deviceRole != .execution,
              base.deviceRole != role, role != .target || base.assignedTarget == nil else { return nil }
        base.countOnly = query.countOnly
        return .init(role: role, base: base, subset: anchor)
    }

    func homeMissingDevice(_ text: String, initial: Bool, caller: UUID) -> HomeMissingDevice? {
        homeMissingDevice(in: homeTurn(text, initial: initial), caller: caller)
    }

    func homeMissingDevice(in turn: HomeTurnIntent, caller: UUID) -> HomeMissingDevice? {
        let request = turn.request
        let query = turn.query
        let namedDraft = turn.writing == .compose && request.quoted && turn.operation == .draft
        guard (turn.writing == .none && turn.operation == .progress) || namedDraft,
              !request.subject.ambiguous, !request.originClause.blocked,
              !request.language.negatesStatus, !request.language.unsupportedFilter,
              !request.earlierPopulation, !request.groupsByOrigin, !request.asksForExternalProof,
              !request.language.refersToList, !request.language.exceptionsOnly,
              !request.language.priorReplyGroup, !query.retryAdvice,
              query.positions.isEmpty, query.absolutePosition == nil, !query.currentPage else { return nil }

        // The operand may be a device description or an unrecognized
        // alias. Once removed, the same independent query must remain.
        func bounded(_ role: HomeOverviewQuery.DeviceRole, _ residual: HomeTurnIntent) -> HomeMissingDevice? {
            var base = residual.query
            guard role != .execution, !base.conflictingDeviceRoles,
                  !residual.request.subject.ambiguous, !residual.request.originClause.blocked,
                  !residual.request.invalidAssignment, !base.replyCheck, base.relation == nil,
                  base.focus == .progress || base.focus == .review,
                  request.language.states == residual.request.language.states,
                  !base.compare, base.exact || (base.terms.isEmpty &&
                    (!base.statuses.isEmpty || residual.request.language.workspace)) else { return nil }
            if let other = base.deviceRole {
                guard other == (role == .origin ? .target : .origin),
                      let id = base.resolveDevice(in: self, caller: caller),
                      (try? requirePairedDevice(id)) != nil,
                      other != .origin || residual.request.originClause.name != nil || residual.request.localDevice
                else { return nil }
            }
            base.countOnly = base.countOnly || query.countOnly
            return .init(role: role, base: base)
        }
        if let role = request.unfilledRole { return bounded(role, turn) }
        guard query.deviceRole != nil || query.conflictingDeviceRoles || request.containsTargetRestriction,
              query.resolveDevice(in: self, caller: caller) == nil else { return nil }
        let body = request.subject.body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !body.contains(/\b(?:not|or|nor|except|since|between|yesterday|today|tomorrow|before|after|last|without|projects?|areas?)\b|不含|排除|不是|并非|或者|还是|项目|领域|昨天|明天|以来|上周|下周/),
              request.quoted || !request.language.states.isEmpty || request.language.workspace else { return nil }
        // Use the same slot boundaries for a missing first argument, a
        // corrected short answer and the rechecked query after a restart.
        for argument in HomeOriginClause.arguments(body) {
            let role = argument.role
            var phrase = argument.value
            var range = argument.range
            let key = HomeOverviewQuery.key(phrase)
            guard !key.isEmpty, !app.devices.contains(where: { homeOverviewDeviceName($0.id).map(HomeOverviewQuery.key) == key }) else { continue }
            // A predicate can follow a noun phrase without a relative
            // clause. Only split an unresolved operand. Verify the same
            // state again on the remaining question before saving it.
            if !request.language.states.isEmpty, body[range].hasSuffix(phrase),
               let split = phrase.lastIndex(where: \.isWhitespace) {
                let tail = phrase[split...]
                if HomeWorkspaceLanguage(String(tail)).states == request.language.states {
                    range = range.lowerBound..<body.index(range.upperBound, offsetBy: -tail.count)
                    phrase = String(phrase[..<split])
                }
            }
            var rest = body.replacingCharacters(in: range, with: " ")
            rest = rest.replacing(/这一项|那一项|这项|任务里|任务中/, with: " ")
            // A detached clause cannot silently consume the state, title
            // or a second role. Prove the other role independently.
            // A short title-only subject can otherwise look like an
            // unrelated fragment once its missing operand is removed.
            // Restore the protected title, never the proposed device.
            let label = request.subject.label
            let subject = label.map { " “" + $0 + "”" } ?? ""
            let other = homeTurn(rest + subject, initial: true)
            guard label == nil || other.request.subject.label == label,
                  other.query.deviceRole != nil || HomeListIntent.containsOnlyPredicates(rest) ||
                      (namedDraft && other.writing == .compose && other.query.exact),
                  !phrase.contains(/\b(?:queued|failed|completed|running|from|on|origin|target)\b|排队|完成|失败|目标|发起|正在/) else { continue }
            if let result = bounded(role, other) { return result }
        }
        return nil
    }
}

extension HomeOverviewPage {
    /// Never let a failed attempt to add a device fall through to an old,
    /// broader selection on the next count, page or reply check.
    static func unverifiedDevice() -> Self {
        var page = Self(.choose)
        page.issue = .uncertainFilter
        return page
    }
}

extension HomeTurnIntent {
    func updatesTarget(inList: Bool = false) -> Bool {
        let editing = inList && (update == .replaceTarget || request.subsetRequest)
        guard !request.quoted, !request.subject.ambiguous, !request.wholeWorkspace,
              !request.language.workspace || request.language.refersToList || editing,
              operation == .progress, !query.replyCheck,
              request.language.states.isEmpty || editing else { return false }
        return request.assignedTarget != nil && request.originClause.name == nil
    }

    func addingTarget(to previous: HomeOverviewQuery) -> HomeOverviewQuery? {
        guard updatesTarget(inList: true), let id = request.assignedTarget, previous.focus == .progress,
              !previous.replyCheck, !previous.retryAdvice, !query.recent,
              !request.language.negatesStatus, !request.language.unsupportedFilter,
              !request.language.inclusiveScope, request.language.states.count <= 1,
              previous.deviceRole != .execution, query.positions.isEmpty,
              query.absolutePosition == nil, !query.currentPage, !query.compare else { return nil }
        var amended = previous
        if request.subsetRequest, let bound = previous.assignedTarget {
            // Keep the original binding in the cursor. Replay resolves
            // the second operand again from the target edit itself.
            guard previous.intersectingTarget == nil || previous.intersectingTarget == id else { return nil }
            amended.intersectingTarget = id == bound ? nil : id
        } else {
            amended.assignedTarget = id
            amended.intersectingTarget = nil
        }
        if previous.deviceRole == nil { amended.deviceRole = .target }
        amended.countOnly = query.countOnly
        return amended
    }
}

extension HomeListIntent {
    var containsTargetRestriction: Bool {
        let body = subject.body.lowercased()
        return body.contains(HomeOriginClause.targetPrefix) || body.contains(HomeOriginClause.targetAscription) ||
            body.contains(/\brun (?:it )?on\b/) ||
            !HomeOriginClause.sites(in: body).isEmpty
    }
}

extension HomeOriginClause {
    /// Keep the role when a noun describes a device without naming it.
    /// Quotes inside that description do not name another task.
    /// Keep the entire original turn for replay, including its draft request.
    static func unfilledOperand(in text: String) -> (role: HomeOverviewQuery.DeviceRole?, text: String)? {
        guard text.localizedCaseInsensitiveContains("device") || text.localizedCaseInsensitiveContains("computer") ||
                text.contains("设备") || text.contains("电脑") || text.contains("发起端") else { return nil }
        let noun = /(?i)\b(?:(?:the |a )?(?:device|computer) (?:I |we )?(?:call|named?|refer to as)\s*[“"「][^”"」\n]{1,64}[”"」]|(?:a|one|the)\s+(?:(?:particular|specific|certain|single)\s+(?:(?:source|originating|target) )?|(?:source|originating|target) )(?:device|computer)\b)|(?:(?:我|我们)?(?:叫作?|称为|叫做)\s*[“"「][^”"」\n]{1,64}[”"」]的那台|(?:其中)?一台|某一?台)(?:来源|目标)?(?:设备|电脑)|(?:发起(?:设备|端)|目标设备)(?=的)/
        let descriptions = text.matches(of: noun)
        guard descriptions.count == 1, let description = descriptions.first else { return nil }
        let before = String(text[..<description.range.lowerBound])
        let after = text[description.range.upperBound...]
        let prefix = before.lowercased()
        // A bare role can be missing its name. A role governed by a
        // preceding name (possibly shared by both roles) is not empty.
        if description.output.hasPrefix("发起") || description.output == "目标设备" {
            guard HomeListIntent.containsOnlyPredicates(prefix) else { return nil }
        }
        let direction: HomeOverviewQuery.DeviceRole
        var range = description.range
        if let target = prefix.matches(of: targetPrefix).last, target.range.upperBound == prefix.endIndex {
            direction = .target
            range = text.index(description.range.lowerBound, offsetBy: -target.output.count)..<range.upperBound
        } else if let source = prefix.firstMatch(of: /\b(?:from|(?:originated|started|initiated|submitted) (?:by|on))\s+$/) {
            direction = .origin
            range = text.index(description.range.lowerBound, offsetBy: -source.output.count)..<range.upperBound
        } else if let verb = after.prefixMatch(of: /(?:上)?(?:发起|提交|创建)/) {
            direction = .origin
            let prep = prefix.firstMatch(of: /(?:从|由|来自)\s*$/)
            // A bare quantity must be governed by the source preposition.
            // Otherwise it may be the tail of a longer device description.
            if description.output.hasPrefix("一台"), !prefix.isEmpty, prep == nil { return nil }
            range = text.index(description.range.lowerBound, offsetBy: -(prep?.output.count ?? 0))..<verb.range.upperBound
        } else {
            let label = description.output.lowercased()
            if label.contains(/\b(?:source|originating)\b|来源|发起/) { direction = .origin }
            else if label.contains(/\btarget\b|目标/) { direction = .target }
            else if !prefix.contains(targetPrefix), after.contains("的"),
                    HomeWorkspaceLanguage.subject(String(after)).label != nil {
                // A device modifies a named task but its direction is
                // unknown. The title alone cannot identify that task.
                return (nil, text)
            } else { return nil }
        }
        guard !HomeWorkspaceLanguage.subject(before).ambiguous else { return nil }
        // Excluding, comparing, or combining devices cannot be completed
        // safely by providing just one name.
        let rest = text.replacingCharacters(in: range, with: " ")
        // When the noun is itself the term being defined, leave it for
        // the ordinary definition classifier rather than creating a gap.
        if rest.lowercased().wholeMatch(of: /\s*(?:what\s+is|(?:please )?explain what\s+means|what does\s+mean)[\s?!.]*/) != nil { return nil }
        guard !rest.lowercased().contains(/\b(?:not|except|without|excluding|neither|either|or)\b|不含|并非|不是|排除|或者|还是/) else { return nil }
        return (direction, rest)
    }
}

import AidesCore
import Foundation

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
        var page = HomeOverviewPage(.progress)
        page.unresolvedDevice = true
        page.pendingLookup = index
        page.pendingSubset = subset
        page.deviceRole = role
        page.namedLookup = base.exact
        page.restrictions = HomeSearchRestrictions(query: base, selected: base.resolveDevice(in: state, caller: caller))
        if base.statuses.count == 1 { page.status = base.statuses.first }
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
        var retained = base
        if role == .target { retained.assignedTarget = nil }
        if retained.deviceRole == role {
            retained.deviceRole = nil
            retained.participant = nil
        }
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
        if let role = request.unfilledRole {
            // Only a bounded, independent task lookup can take a bare
            // device answer. A previously selected group needs its own
            // membership proof. External actions and revisions are never
            // inferred from a short name.
            guard query.exact, !query.conflictingDeviceRoles, query.deviceRole == nil,
                  query.assignedTarget == nil, !request.subject.ambiguous,
                  !request.language.unsupportedFilter, !request.language.negatesStatus,
                  !request.groupsByOrigin, !request.asksForExternalProof,
                  !request.earlierPopulation, !request.language.priorReplyGroup,
                  query.positions.isEmpty, query.absolutePosition == nil, !query.currentPage,
                  !query.retryAdvice, !query.compare, query.relation == nil,
                  turn.operation != .receipt, turn.writing != .revise,
                  query.focus == .review || query.focus == .progress else { return nil }
            var bounded = query
            bounded.replyCheck = false
            return .init(role: role, base: bounded)
        }
        let namedDraft = turn.writing == .compose && request.quoted && turn.operation == .draft
        guard (turn.writing == .none && turn.operation == .progress) || namedDraft,
              !request.subject.ambiguous, !request.originClause.blocked,
              !request.language.negatesStatus, !request.language.unsupportedFilter,
              !request.earlierPopulation, !request.groupsByOrigin,
              !request.language.refersToList, !request.language.exceptionsOnly,
              query.positions.isEmpty, query.absolutePosition == nil, !query.currentPage,
              !request.asksForExternalProof, query.deviceRole != nil || query.conflictingDeviceRoles,
              query.resolveDevice(in: self, caller: caller) == nil else { return nil }
        if var base = turn.replacingOrigin(with: .caller) {
            base.deviceRole = nil
            base.participant = nil
            return .init(role: .origin, base: base)
        }
        let body = request.subject.body.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !body.contains(/\b(?:not|or|nor|except|since|between|yesterday|today|tomorrow|before|after|last|without|projects?|areas?)\b|不含|排除|不是|并非|或者|还是|项目|领域|昨天|明天|以来|上周|下周/),
              request.quoted || !request.language.states.isEmpty || request.language.workspace else { return nil }
        // Use the same slot boundaries for a missing first argument, a
        // corrected short answer and the rechecked query after a restart.
        for argument in HomeOriginClause.arguments(body) {
            let role = argument.role
            let phrase = argument.value
            let range = argument.range
            let key = HomeOverviewQuery.key(phrase)
            guard !key.isEmpty, !app.devices.contains(where: { homeOverviewDeviceName($0.id).map(HomeOverviewQuery.key) == key }) else { continue }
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
            guard !other.request.subject.ambiguous, label == nil || other.request.subject.label == label,
                  !other.request.originClause.blocked else { continue }
            let otherRole = other.query.deviceRole
            if otherRole != nil {
                guard otherRole == (role == .origin ? .target : .origin),
                      other.query.resolveDevice(in: self, caller: caller) != nil,
                      other.query.terms == (label.map { [$0] } ?? []),
                      !other.query.conflictingDeviceRoles else { continue }
                // Never reinterpret an unbound second qualifier as a
                // device name just because a title was retained.
                if otherRole == .origin, other.request.originClause.name == nil, !other.request.localDevice { continue }
            } else if other.query.conflictingDeviceRoles || (!HomeListIntent.containsOnlyPredicates(rest) &&
                         !(namedDraft && other.writing == .compose && other.query.exact)) { continue }
            guard request.language.states == other.request.language.states,
                  !phrase.contains(/\b(?:queued|failed|completed|running|from|on|origin|target)\b|排队|完成|失败|目标|发起|正在/) else { continue }
            var base = other.query
            base.focus = other.query.focus == .review ? .review : .progress
            base.countOnly = query.countOnly || other.query.countOnly
            if let label = request.subject.label { base.exact = true; base.terms = [label] }
            guard base.exact || base.terms.isEmpty, !base.replyCheck, base.relation == nil else { continue }
            return .init(role: role, base: base)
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
    var updatesTarget: Bool {
        guard !request.quoted, !request.subject.ambiguous, !request.wholeWorkspace,
              !request.language.workspace || request.language.refersToList,
              operation == .progress, !query.replyCheck,
              request.language.states.isEmpty else { return false }
        return request.assignedTarget != nil && request.originClause.name == nil
    }

    func addingTarget(to previous: HomeOverviewQuery) -> HomeOverviewQuery? {
        guard updatesTarget, let id = request.assignedTarget, previous.focus == .progress,
              !previous.replyCheck, !previous.retryAdvice, !query.recent,
              previous.deviceRole != .execution, query.positions.isEmpty,
              query.absolutePosition == nil, !query.currentPage, !query.compare else { return nil }
        var amended = previous
        amended.assignedTarget = id
        if previous.deviceRole == nil { amended.deviceRole = .target }
        amended.countOnly = query.countOnly
        return amended
    }
}

extension HomeListIntent {
    var containsTargetRestriction: Bool {
        let body = subject.body.lowercased()
        return body.contains(HomeOriginClause.targetPrefix) ||
            body.contains(/\b(?:as (?:the |their )?target|run (?:it )?on)\b/) ||
            !HomeOriginClause.sites(in: body).isEmpty
    }
}

extension HomeOriginClause {
    /// Keep the role when a noun describes a device without naming it.
    /// Quotes inside that description do not name another task.
    /// Keep the entire original turn for replay, including its draft request.
    static func unfilledOperand(in text: String) -> (role: HomeOverviewQuery.DeviceRole, text: String)? {
        guard text.localizedCaseInsensitiveContains("device") || text.localizedCaseInsensitiveContains("computer") ||
                text.contains("设备") || text.contains("电脑") else { return nil }
        let noun = /(?i)\b(?:(?:the |a )?(?:device|computer) (?:I |we )?(?:call|named?|refer to as)\s*[“"「][^”"」\n]{1,64}[”"」]|(?:a|one|the)\s+(?:(?:particular|specific|certain|single)\s+(?:(?:source|originating|target) )?|(?:source|originating|target) )(?:device|computer)\b)|(?:(?:我|我们)?(?:叫作?|称为|叫做)\s*[“"「][^”"」\n]{1,64}[”"」]的那台|其中一台|某一?台)(?:来源|目标)?(?:设备|电脑)/
        let descriptions = text.matches(of: noun)
        guard descriptions.count == 1, let description = descriptions.first else { return nil }
        let before = String(text[..<description.range.lowerBound])
        let after = text[description.range.upperBound...]
        let prefix = before.lowercased()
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
            range = text.index(description.range.lowerBound, offsetBy: -(prep?.output.count ?? 0))..<verb.range.upperBound
        } else {
            let label = description.output.lowercased()
            if label.contains(/\b(?:source|originating)\b|来源/) { direction = .origin }
            else if label.contains(/\btarget\b|目标/) { direction = .target }
            else { return nil }
        }
        guard !HomeWorkspaceLanguage.subject(before).ambiguous else { return nil }
        // Excluding, comparing, or combining devices cannot be completed
        // safely by providing just one name.
        let rest = text.replacingCharacters(in: range, with: " ")
        guard !rest.lowercased().contains(/\b(?:not|except|without|excluding|neither|either|or)\b|不含|并非|不是|排除|或者|还是/) else { return nil }
        return (direction, rest)
    }
}

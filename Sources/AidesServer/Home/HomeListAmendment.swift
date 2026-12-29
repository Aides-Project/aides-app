import AidesCore
import Foundation

/// One field of an existing search. No device or permission is supplied by
/// the proposer. The same typed edit replays against the saved search.
enum HomeListAmendment: Equatable {
    typealias Role = HomeOverviewQuery.DeviceRole
    case replace(Role, UUID)
    case remove(Role)
    case status(WorkStatus)

    var role: Role? {
        switch self {
        case let .replace(role, _), let .remove(role): return role
        case .status: return nil
        }
    }

    func applying(to search: HomeOverviewQuery, in state: ServerState, caller: UUID,
                  restoring pin: HomeSearchRestrictions? = nil) -> HomeOverviewQuery? {
        guard search.focus == .progress, !search.exact, search.terms.isEmpty, !search.replyCheck,
              !search.retryAdvice, search.relation == nil, search.deviceRole != .execution,
              search.intersectingTarget == nil else { return nil }
        // A named exception belongs to a particular population. Plain
        // negative predicates remain attached to the amended search.
        if case .task = search.exclusion { return nil }
        if let pin {
            // A cursor retains only the last edit of each field. The
            // initial question may predate the first use of that field.
            let origin = pin.role == .origin ? pin.device : nil
            let bound = role == .origin ? origin : pin.assignedTarget
            switch self {
            case .replace(_, let id): guard bound == id else { return nil }
            case .remove: guard bound == nil else { return nil }
            case .status(let value): guard pin.states == [value] else { return nil }
            }
        } else {
            if role == .origin, search.deviceRole != .origin { return nil }
            if role == .target, search.assignedTarget == nil { return nil }
            if case .status = self, search.statuses.isEmpty { return nil }
        }
        switch self {
        case let .replace(field, id):
            guard let name = state.homeOverviewDeviceName(id),
                  (try? state.requirePairedDevice(id)) != nil else { return nil }
            return HomeMissingDevice(role: field, base: search)
                .choosing(.named(HomeOverviewQuery.key(name)), in: state, caller: caller)
        case let .remove(field):
            let next = search.removing(field)
            return next.deviceRole != nil || !next.statuses.isEmpty ? next : nil
        case let .status(value):
            var next = search
            next.statuses = [value]
            return next
        }
    }

    // Account for both sides. A second operand, a condition, a title,
    // an exclusion, or an unknown remainder cannot be discarded.
    private static func parts(_ text: String) -> String? {
        let punctuation = CharacterSet(charactersIn: "。.!！?？").union(.whitespacesAndNewlines)
        let clauses = text.lowercased().trimmingCharacters(in: punctuation)
            .split(omittingEmptySubsequences: false, whereSeparator: { ",，;；".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard clauses.count == 2, clauses.allSatisfy({ !$0.isEmpty }) else { return nil }
        var predicate: String?
        for part in clauses {
            let unchanged = part.wholeMatch(of: /(?:keep|leave) (?:everything else|(?:the )?other (?:conditions|filters|settings))(?: unchanged)?|(?:其他|其余|余下)(?:条件|要求|设置)?(?:不变|照旧|保留|别动)/) != nil
            let replay = part.wholeMatch(of: /(?:same|repeat the) (?:question|search|query)|重新(?:查|查询)(?:一次)?/) != nil
            if unchanged || replay { continue }
            guard predicate == nil else { return nil }
            predicate = part
        }
        return predicate
    }

    init?(_ text: String, in state: ServerState) {
        guard text.utf8.count <= 512, let raw = Self.parts(text) else { return nil }
        let subject = HomeWorkspaceLanguage.subject(text)
        guard subject.label == nil, !subject.ambiguous else { return nil }
        if case .status(let values) = HomeListIntent(raw).filterDirective, values.count == 1,
           let value = values.first {
            self = .status(value)
            return
        }
        if let release = HomeTurnIntent.releaseClause(raw), release.rest.isEmpty, let role = release.role {
            self = .remove(role)
            return
        }
        let field: Role?
        let value: String
        if let pair = raw.wholeMatch(of: /(?:please )?(?:set|change|switch) (?:the )?(.+?) to (.+)/) {
            let name = String(pair.1).replacing(/\s(?:device|filter)$/, with: "")
            field = HomeListIntent.roleName(name)
            value = String(pair.2)
        } else if let pair = raw.wholeMatch(of: /请?(?:把|将)?(.+?)(?:改为|换成|改成)\s*(.+)/) {
            let name = String(pair.1).replacing(/^执行(?=目标)/, with: "")
            field = HomeListIntent.roleName(name)
            value = String(pair.2)
        } else {
            // An attributed device without a role verb is not a valid
            // change. Require one complete, governed argument.
            let noun = raw.replacing(/^(?:this time |换成|改成|改为)/, with: "")
            guard noun != raw else { return nil }
            let sites = HomeOriginClause.arguments(noun)
            guard sites.count == 1, let site = sites.first,
                  site.range == noun.startIndex..<noun.endIndex else { return nil }
            field = site.role
            value = site.value.trimmingCharacters(in: .whitespaces)
        }
        guard let field, field != .execution else { return nil }
        let devices = HomeCorrectionDevices(in: state).devices.filter { $0.name.lowercased() == value }
        guard devices.count == 1, let id = devices.first?.id else { return nil }
        self = .replace(field, id)
    }
}

/// A continuation may request a count and change at most one field.
/// The output projection never changes membership. A release quantifies
/// over one role; a negative device or "of those" is not a release.
struct HomeRouteUpdate {
    let field: HomeListAmendment?
    let count: Bool

    init?(_ text: String, in state: ServerState) {
        guard text.utf8.count <= 512 else { return nil }
        let subject = HomeWorkspaceLanguage.subject(text)
        guard subject.label == nil, !subject.ambiguous else { return nil }
        let raw = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "。！.!?？")))
        let amount = /\b(?:how many|count)\b|多少|几[项条个]|数数/
        count = raw.contains(amount)
        if count && raw.wholeMatch(of: /(?:how many (?:does that leave|are (?:there|on (?:that|the) list))|(?:can i get |give me )?a count)|(?:那么?|这样)?(?:算下来|一共|总共|先)?(?:数数)?有?(?:多少|几)[项条个]?/) != nil {
            field = nil
            return
        }

        let clause = raw
            .replacing(/^(?:now |actually,\s*|(?:这次|接下来|先))/, with: "")
            .replacing(/(?:[，,]\s*)?(?:列出来吧?|再查一下|还有多少|有几[项条]|this time)$/, with: "")
            .trimmingCharacters(in: .whitespaces)
        // Quantifiers only govern the immediately attached device role.
        // "Both" is not a universal quantifier in a larger inventory.
        let all = clause.replacing(/^(?:include|count)\s+/, with: "")
        if all != clause {
            if all.wholeMatch(of: /(?:all|both) (?:destinations|targets|origins|sources)/) != nil {
                if all.hasPrefix("both "), HomeCorrectionDevices(in: state).devices.count != 2 { return nil }
                field = .remove(all.hasSuffix("targets") || all.hasSuffix("destinations") ? .target : .origin)
                return
            }
            if all.wholeMatch(of: /(?:submissions|tasks|jobs) from (?:any|either) (?:computer|device)/) != nil {
                if all.contains("either "), HomeCorrectionDevices(in: state).devices.count != 2 { return nil }
                field = .remove(.origin)
                return
            }
        }
        let any = clause.replacing(/^(?:不用管|不再?管|不再?限[定制]?)(?:是)?/, with: "")
            .replacing(/(?:都算呢?|了)$/, with: "")
        if any != clause, clause.hasPrefix("不") || clause.contains("都算") {
            if any.wholeMatch(of: /从哪台(?:提交|发起|发出)(?:去)?的?/) != nil {
                field = .remove(.origin)
                return
            }
            if any.wholeMatch(of: /(?:在|交给)哪台(?:跑|执行|处理)的?/) != nil {
                field = .remove(.target)
                return
            }
        }

        let status = HomeWorkspaceLanguage(raw).states
        if status.count == 1, let value = status.first, !raw.contains(HomeListIntent.subsetCue),
           raw.contains(/\binstead\b|same route|其他条件|其余条件|^这次|^再看|^还是这/) {
            let rest = raw.replacing(/\b(?:instead|same route|let['’]s look at)\b|(?:其他|其余)条件(?:照旧|不变)|还是这两台|这次|再看看|还在/, with: "")
                .replacing(/\b(?:show|list|me|the|ones|jobs|tasks|for|queued|failed|completed)\b|只看|列出|看看|任务|失败|排队|已完成|正在|的|有哪些/, with: "")
            if rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ",，"))).isEmpty {
                field = .status(value)
                return
            }
        }

        // A role and one *complete* alias must consume the edit. Sharing
        // the role decoder with the role prompt prevents ID reinterpretation.
        let role: HomeListAmendment.Role?
        let name: String
        if let pair = clause.wholeMatch(of: /(?:switch|change|set) (?:the )?(.+?) to (.+)/) {
            role = HomeListIntent.roleName(String(pair.1))
            name = String(pair.2)
        } else if let pair = clause.wholeMatch(of: /make (.+) (?:the )?(\w+)/) {
            role = HomeListIntent.roleName(String(pair.2))
            name = String(pair.1)
        } else if let pair = clause.wholeMatch(of: /(?:把|将)?(.+?)(?:换成|改成|改为)\s*(.+)/) {
            role = HomeListIntent.roleName(String(pair.1))
            name = String(pair.2)
        } else { return nil }
        guard let role else { return nil }
        let choices = HomeCorrectionDevices(in: state).devices.filter { $0.name.lowercased() == name }
        guard choices.count == 1, let chosen = choices.first else { return nil }
        field = .replace(role, chosen.id)
    }
}

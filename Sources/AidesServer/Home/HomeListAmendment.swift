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

    func applying(to search: HomeOverviewQuery, in state: ServerState, caller: UUID) -> HomeOverviewQuery? {
        guard search.focus == .progress, !search.exact, search.terms.isEmpty, !search.replyCheck,
              !search.retryAdvice, search.relation == nil, search.deviceRole != .execution,
              search.intersectingTarget == nil, search.exclusion == nil else { return nil }
        if role == .origin, search.deviceRole != .origin { return nil }
        if role == .target, search.assignedTarget == nil { return nil }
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
            guard !search.statuses.isEmpty else { return nil }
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

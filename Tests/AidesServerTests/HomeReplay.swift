#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// These are calls to the host used by paired clients. Neither a real Home
/// view nor an OS notification center is opened by this test.
extension HomeReplayTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_REPLAY_INPUT"] != nil))
    func batch() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = URL(filePath: try #require(env["AIDES_HOME_REPLAY_INPUT"]))
        let destination = URL(filePath: try #require(env["AIDES_HOME_REPLAY_OUTPUT"]))
        let bytes = try Data(contentsOf: source)
        let rows = bytes.split(separator: 10)
        guard !rows.isEmpty else { throw HomeReplay.Invalid.story }
        let encoder = AppJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        var ids = Set<String>()
        var output = Data()
        for (index, row) in rows.enumerated() {
            do {
                let report = try await HomeReplay.run(Data(row))
                guard ids.insert(report.id).inserted else { throw HomeReplay.Invalid.story }
                output.append(try encoder.encode(report))
                output.append(10)
            } catch {
                Issue.record("Home replay failed at record \(index + 1)")
                throw error
            }
        }
        try output.write(to: destination, options: .withoutOverwriting)
    }
}

enum HomeReplay {
    enum Invalid: Error { case story, event, fixture, item, input }
    enum Fixture: String, Decodable { case empty, approval, calendar, accounts, tasks }
    enum Device: String, Codable { case owner, peer }

    struct Story: Decodable {
        let id: String
        let fixture: Fixture
        let localOnly: Bool?
        let tasks: [HomeReplayTasks.Seed]?
        let events: [Event]
    }

    struct Event: Decodable {
        let op: String
        let device: Device?
        let save: String?
        let use: String?
        let conversation: String?
        let task: String?
        let index: Int?
        let seconds: Int?
        let time: String?
        let text: String?
        let language: String?
        let value: Bool?
        let kind: HomeAgentItem.Kind?
        let count: Int?
        let inspectPlan: Bool?

        func interval(default fallback: Int) throws -> TimeInterval {
            let number = seconds ?? fallback
            guard (0...31_536_000).contains(number) else { throw Invalid.input }
            return TimeInterval(number)
        }
    }

    /// Reconstructed from device-authorized, live facts. The ledger stores
    /// the version key and its receipts, not a copy of the source or kind.
    struct Derived: Encodable, Equatable {
        let kind: HomeAgentItem.Kind
        let id: String
        let version: String
        let indexed: Bool
        let count: Int
    }

    struct Receipt: Encodable {
        let read: Bool
        let dismissed: Bool
        let snoozedUntil: Date?
        let followUntil: Date?
        let delivery: String?
        let claimedHere: Bool
    }

    /// Derived only for a successful question, against its input snapshot.
    /// No new source data, model credentials or generated text are recorded.
    struct Plan: Encodable {
        let shown: Int
        let totalMatches: Int?
        let hasMore: Bool
        let continuation: Bool
        let permitsGeneration: Bool
        let evidenceCount: Int
        let historyCount: Int
        // Diagnostics are enum cases and counters only. Do not emit
        // names, device identities, private text or raw filter terms.
        let operation: String
        let scopeUpdate: String
        let requestedTarget: String
        let requestedOperation: String
        let resultScope: String
        let statusFilterCount: Int
        let replyCount: Int?
        let unresolvedDevice: Bool
        let checksEarlierList: Bool
        let receiptOnly: Bool
        let hasTitle: Bool
        let hasTerms: Bool
        let role: String?
        let issue: String?

        /// Compare the saved query with this plan without serializing
        /// device identities, aliases, request strings or response content.
        struct Transition: Encodable {
            enum Delta: String, Encodable { case absent, added, retained, changed, removed, unresolved }
            let origin: Delta
            let target: Delta
            let status: Delta
            let inherited: Bool
            let counting: Bool

            init(_ prior: HomeOverviewCursor?, _ next: HomeOverviewPage) {
                let old = prior?.restrictions
                let new = next.restrictions
                inherited = prior != nil && next.refreshedSearch == prior?.search
                counting = next.countOnly
                func delta<T:Equatable>(_ before: T?, _ after: T?) -> Delta {
                    guard new != nil, next.issue == nil else { return .unresolved }
                    guard let before else { return after == nil ? .absent : .added }
                    guard let after else { return .removed }
                    return before == after ? .retained : .changed
                }
                origin = delta(old?.role == .origin ? old?.device : nil, new?.role == .origin ? new?.device : nil)
                target = delta(old?.assignedTarget, new?.assignedTarget)
                status = delta(old?.states.isEmpty == false ? old?.states : nil,
                               new?.states.isEmpty == false ? new?.states : nil)
            }
        }
        var transition: Transition?

        enum Clarification: String, Encodable {
            case nameNotMatched, nameAmbiguous, roleUnresolved, deviceNotMatched
            case noVerifiedScope, scopeChanged, positionUnavailable, scopeTooBroad
            case unsupportedTime, unsupportedState, unsupportedAction
            case uncertainFilter, chooseSubject
        }
        enum Anchor: String, Encodable { case none, pendingDevice, list, selection }
        let clarification: Clarification?
        let priorAnchor: Anchor
        let pendingDevice: Bool

        // Describe only the authorized input plan. No second search for
        // matches or device aliases, including for unsuccessful queries.
        private static func diagnostic(_ reply: HomeReplyPlan, query: HomeOverviewQuery, anchor: Anchor) -> Clarification? {
            let page = reply.page
            if page.pendingOrigin?.awaitingRole != nil { return .roleUnresolved }
            if page.unresolvedDevice { return .deviceNotMatched }
            switch page.issue {
            case .changed: return .scopeChanged
            case .unavailable: return .positionUnavailable
            case .ambiguous: return .nameAmbiguous
            case .narrow: return .scopeTooBroad
            case .uncertainFilter, nil: break
            }
            if query.exact, page.totalMatches == 0 { return .nameNotMatched }
            if page.focus == .change { return .unsupportedAction }
            guard page.focus == .choose || page.issue == .uncertainFilter else { return nil }
            let intent = reply.requested.request
            let language = intent.language
            if intent.subject.ambiguous { return .nameAmbiguous }
            if language.negatesStatus || language.unsupportedFilter && !language.states.isEmpty {
                return .unsupportedState
            }
            if language.text.contains(/\b(?:yesterday|today|since|between|last week|this week)\b|昨天|今天|上周|本周|以来/) {
                return .unsupportedTime
            }
            if intent.asksForExternalProof || language.awaitedActor == .other { return .unsupportedAction }
            if query.conflictingDeviceRoles || intent.topicClarification != nil { return .roleUnresolved }
            if intent.originClause.blocked { return .uncertainFilter }
            if reply.requested.target == .single, query.positions.isEmpty, query.absolutePosition == nil,
               !language.exceptionsOnly && !language.refersToList { return .chooseSubject }
            if query.deviceRole != nil || intent.amendsOrigin { return .noVerifiedScope }
            if anchor == .none && (language.refersToList || language.exceptionsOnly ||
                query.focus == .more || query.requiresList || query.absolutePosition != nil) { return .noVerifiedScope }
            if page.issue == .uncertainFilter || !query.terms.isEmpty || language.unsupportedFilter {
                return .uncertainFilter
            }
            return .chooseSubject
        }

        init(_ reply: HomeReplyPlan, state: ServerState) {
            let query = reply.requested.query
            scopeUpdate = String(describing: reply.requested.update)
            requestedTarget = String(describing: reply.requested.target)
            requestedOperation = String(describing: reply.requested.operation)
            let prior = state.homeAgent?.conversations.first {
                $0.value.id == reply.conversation.id && $0.owner == reply.device
            }
            if HomeReplyHistory.freshTopic(reply.question) { priorAnchor = .none }
            else if prior?.pendingOrigin != nil || prior?.pendingLookup != nil { priorAnchor = .pendingDevice }
            else if prior?.previousList != nil { priorAnchor = .list }
            else if let cursor = prior?.overviewCursor {
                let turns = reply.conversation.turns
                let named = turns.indices.contains(cursor.search) &&
                    HomeWorkspaceLanguage.subject(turns[cursor.search].question).label != nil
                priorAnchor = named && cursor.shown == 1 && prior?.overviewScope?.partial != true ? .selection : .list
            } else { priorAnchor = .none }
            if ProcessInfo.processInfo.environment["AIDES_HOME_ROUTE_TRACE"] == "1" {
                let cursor = prior?.pendingOrigin?.cursor ?? prior?.overviewCursor
                transition = Transition(priorAnchor == .none ? nil : cursor, reply.page)
            }
            pendingDevice = reply.page.pendingOrigin != nil || reply.page.pendingLookup != nil
            clarification = Self.diagnostic(reply, query: query, anchor: priorAnchor)
            operation = String(describing: query.focus)
            resultScope = String(describing: reply.page.focus)
            statusFilterCount = query.statuses.count
            unresolvedDevice = reply.page.unresolvedDevice
            replyCount = reply.page.issue == nil && reply.page.totalMatches != nil ? reply.page.replyCount : nil
            checksEarlierList = reply.page.coverageCursor != nil
            receiptOnly = reply.page.receiptOnly
            hasTitle = HomeWorkspaceLanguage.subject(reply.question).label != nil
            hasTerms = !query.terms.isEmpty
            role = (reply.page.deviceRole ?? query.deviceRole).map { String(describing: $0) }
            issue = reply.page.issue.map { String(describing: $0) }
            shown = reply.page.rows.count
            totalMatches = reply.page.totalMatches
            hasMore = reply.page.hasMore
            continuation = reply.page.continuation
            permitsGeneration = reply.supportsGeneration
            evidenceCount = permitsGeneration ? reply.page.lines(chinese: reply.chinese, forModel: true).count : 0
            historyCount = permitsGeneration ? reply.modelHistory.count : 0
        }
    }

    struct Step: Encodable {
        let op: String
        let device: Device
        let at: Date
        var status = 200
        var snapshot: HomeAgentSnapshot?
        var plan: Plan?
        var granted: Bool?
        var peerGranted: Bool?
        var indexed = 0
        var revision = 0
        var chats = 0
        var messages = 0
        var runs = 0
        var calls = 0
        var nextCheck: Date?
        var claims = 0
        var elapsedMS = 0.0
        var taskStatus: WorkStatus?
        var taskVersion: String?
        var derived: [Derived] = []
        var receipts: [String: Receipt] = [:]

        /// Pure inspection of the post-event value already used for the
        /// counters. No Home request, new transaction or additional tick.
        mutating func observe(_ state: ServerState, device: UUID, now: Date, dismissed: HomeAgentItem?, task: UUID? = nil) {
            guard status == 200, (try? state.requirePairedDevice(device)) != nil,
                  let workspace = state.workspaceID else { return }
            let ledger = state.homeAgent ?? HomeAgentLedger(workspace: workspace)
            guard ledger.workspace == workspace, ledger.active(now) else { return }
            let candidates = state.homeCandidates(for: device, now: now)
            if let task, let offset = state.homeRunOffset(task),
               let row = state.homeOverviewTask(at: offset, device: device, now: now),
               row.status != .waiting || candidates.contains(where: {
                   $0.taskID == task && ledger.visible($0, now: now) && state.permitsHomeAction($0)
               }) {
                taskStatus = row.status
                taskVersion = row.reference.version
            }
            for item in candidates where state.permitsHomeAction(item) {
                let entry = ledger.entries[item.version]
                if ledger.visibleKind(item, now: now) {
                    derived.append(.init(kind: item.kind, id: item.id, version: item.version,
                                         indexed: entry != nil, count: item.count))
                } else if op != "dismiss" || dismissed?.id != item.id || dismissed?.version != item.version ||
                            entry?.dismissed != true {
                    // A successful dismissal may report the exact selection
                    // just acted on, never an older or hidden projection.
                    continue
                }
                if let entry {
                    receipts[item.version] = .init(read: entry.read, dismissed: entry.dismissed,
                        snoozedUntil: entry.snoozedUntil, followUntil: ledger.following[item.id],
                        delivery: entry.delivery?.rawValue, claimedHere: entry.deliveredTo == device)
                }
            }
        }
    }

    struct Report: Encodable {
        let id: String
        var steps: [Step] = []
    }

    static func run(_ data: Data) async throws -> Report {
        let story = try JSONDecoder().decode(Story.self, from: data)
        guard !story.id.isEmpty, !story.events.isEmpty else { throw Invalid.story }
        let host = try await HomeReplayHost(story)
        defer { host.cleanup() }
        var service = host.service
        var now = Date.now
        var report = Report(id: story.id)
        var saved = [String: HomeAgentItem]()
        // Retain only a random identity and the original saved version's
        // label. The host owns all history, including access and revocation.
        var threads = [String: (id: UUID, source: String?)]()
        for event in story.events {
            try Task.checkCancellation()
            if let label = event.conversation {
                guard event.op == "ask", !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw Invalid.input }
            }
            let task = try event.task.map { try host.taskID($0) }
            let start = ContinuousClock.now
            let side = event.device ?? .owner
            let device = side == .owner ? host.owner : host.peer
            // A real proposal can commit across a second boundary. Never
            // inspect it with a clock predating the new receipt timestamp.
            now = max(now, .now)
            if event.op == "tick" { now.addTimeInterval(try event.interval(default: 0)) }
            var step = Step(op: event.op, device: side, at: now)
            do {
                switch event.op {
                case "snapshot":
                    let snapshot = try await service.homeSnapshot(device, now: now)
                    step.snapshot = snapshot
                    if let label = event.save {
                        let index = event.index ?? 0
                        guard snapshot.items.indices.contains(index), saved[label] == nil else { throw Invalid.item }
                        saved[label] = snapshot.items[index]
                    }
                case "tick":
                    try await service.homeTick(now: now)
                case "restart":
                    service = try await AidesService(host: service.host)
                    try await service.homeTick(now: now)
                case "revoke":
                    _ = try await service.revoke(side == .owner ? host.peer : host.owner, deviceID: device)
                case "wrongWorkspace":
                    let change = HomeAgentAction(workspaceID: UUID(), action: .clear)
                    step.snapshot = try await service.homeAction(change, device: device, now: now)
                case "propose", "deny", "noise", "link", "move", "moveOther", "cancelEvent",
                     "revokeCalendar", "fail", "recover", "failOther", "recoverOther":
                    step.taskStatus = try await host.change(event, on: service, device: device, now: now)
                case "startTask", "completeTask", "waitTask", "failTask", "resumeTask", "cancelTask",
                     "excludeTask", "pauseTaskSource", "archiveTaskChat":
                    guard let task else { throw Invalid.input }
                    try await HomeReplayTasks.change(event.op, task: task, on: service, device: device, value: event.value)
                default:
                    let thread = event.conversation.flatMap { threads[$0] }
                    let item = try (event.use ?? thread?.source).map { key in
                        guard let item = saved[key] else { throw Invalid.item }
                        return item
                    }
                    let action = try await Self.action(event, service: service, device: device, item: item,
                                                       conversation: thread?.id, now: now)
                    if event.op == "race" {
                        guard side == .owner else { throw Invalid.event }
                        let active = service, time = now
                        async let first = active.homeClaim(action, device: host.owner, now: time)
                        async let second = active.homeClaim(action, device: host.peer, now: time)
                        let grants = try await (first, second)
                        step.granted = grants.0.granted
                        step.peerGranted = grants.1.granted
                    } else if action.action == .claim {
                        step.granted = try await service.homeClaim(action, device: device, now: now).granted
                    } else {
                        let inspect = event.inspectPlan == true && action.action == .ask
                        let input = inspect ? await service.store.snapshot() : nil
                        step.snapshot = try await service.homeAction(action, device: device, now: now)
                        if let input {
                            step.plan = try Plan(HomeReplyPlan(action, in: input, device: device, now: now), state: input)
                        }
                        if let label = event.conversation, let id = action.conversationID {
                            threads[label] = (id, event.use ?? thread?.source)
                        }
                    }
                }
            } catch let rejection as AbortError where (400...499).contains(rejection.status.code) {
                // Rejected actions are observations, not runner failures.
                step.status = Int(rejection.status.code)
            }
            let elapsed = start.duration(to: .now).components
            step.elapsedMS = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            // Capture committed counters before deriving any classifications.
            let state = await service.store.snapshot()
            step.revision = state.app.revision
            step.indexed = state.homeAgent?.entries.count ?? 0
            step.nextCheck = state.homeAgent?.nextCheck
            step.claims = state.homeAgent?.claims.count ?? 0
            step.chats = state.app.chats.count
            step.messages = state.app.chats.reduce(0) { $0 + $1.messages.count }
            step.runs = state.runs.count
            step.calls = state.context.calls.count
            let observedAt = max(now, .now)
            step.observe(state, device: device, now: observedAt, dismissed: event.use.flatMap { saved[$0] }, task: task)
            if step.status == 200, task == nil, step.taskStatus == nil {
                step.taskStatus = host.taskStatus(in: state, device: device, now: observedAt)
            }
            report.steps.append(step)
        }
        return report
    }

    private static func action(_ event: Event, service: AidesService, device: UUID,
                               item: HomeAgentItem?, conversation: UUID?, now: Date) async throws -> HomeAgentAction {
        let state = await service.store.snapshot()
        guard let workspace = state.workspaceID else { throw Invalid.fixture }
        switch event.op {
        case "notify", "enable", "pause", "mute", "suggestions":
            var change = HomeAgentAction(workspaceID: workspace, action: .settings)
            let ledger = try state.homeLedger(change, device: device)
            var settings = ledger.settings
            settings.notifications = ledger.devices.contains(device)
            let value = event.value ?? true
            switch event.op {
            case "notify": settings.notifications = value
            case "enable": settings.enabled = value
            case "suggestions": settings.suggestions = value
            case "pause": settings.pausedUntil = value ? now.addingTimeInterval(try event.interval(default: 3600)) : nil
            default:
                guard let kind = event.kind else { throw Invalid.input }
                if value { settings.muted.insert(kind) } else { settings.muted.remove(kind) }
            }
            change.settings = settings
            return change
        case "ask":
            guard let text = event.text else { throw Invalid.input }
            var question = HomeAgentAction(workspaceID: workspace, action: .ask, item: item)
            question.question = text
            question.language = event.language ?? "en"
            question.conversationID = conversation ?? UUID()
            return question
        case "clear":
            return HomeAgentAction(workspaceID: workspace, action: .clear)
        case "read", "open", "dismiss", "snooze", "resume", "follow", "unfollow", "claim", "delivered", "failed", "race":
            guard let item, let name = HomeAgentAction.Action(rawValue: event.op == "race" ? "claim" : event.op)
            else { throw Invalid.item }
            var change = HomeAgentAction(workspaceID: workspace, action: name, item: item)
            if name == .snooze || name == .follow { change.until = now.addingTimeInterval(try event.interval(default: 90)) }
            return change
        default: throw Invalid.event
        }
    }
}
#endif

import AidesCore
import Foundation
import Vapor

func registerHomeRoutes(_ api: RoutesBuilder, service: AidesService) {
    let home = api.grouped("home")
    home.get { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.homeSnapshot(device))
    }
    home.post("action") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.homeAction(decode(HomeAgentAction.self, request), device: device))
    }
    home.post("claim") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.homeClaim(decode(HomeAgentAction.self, request), device: device))
    }
}

extension ServerState {
    func homeLedger(_ action: HomeAgentAction, device: UUID) throws -> HomeAgentLedger {
        try requirePairedDevice(device)
        guard workspaceID == action.workspaceID, homeAgent == nil || homeAgent?.workspace == workspaceID else {
            throw Abort(.conflict)
        }
        return homeAgent ?? HomeAgentLedger(workspace: action.workspaceID)
    }

    func homeSource(_ action: HomeAgentAction, device: UUID, now: Date) throws -> HomeCandidate {
        guard let item = homeCandidates(for: device, now: now).first(where: {
            $0.id == action.itemID && $0.version == action.version
        }), permitsHomeAction(item) else { throw Abort(.conflict, reason: "This item has changed. Check Home again.") }
        return item
    }

    mutating func applyHomeAction(_ action: HomeAgentAction, device: UUID, now: Date) throws {
        var ledger = try homeLedger(action, device: device)
        switch action.action {
        case .settings:
            guard var settings = action.settings, settings.version == ledger.settings.version else { throw Abort(.conflict) }
            if let model = settings.modelID, model != ledger.settings.modelID {
                guard HomeInference.profile(model, in: app) != nil else { throw Abort(.badRequest) }
            }
            if settings.notifications { ledger.devices.insert(device) } else { ledger.devices.remove(device) }
            settings.notifications = false
            settings.version += 1
            ledger.settings = settings
        case .clear:
            ledger.conversations.removeAll { $0.owner == device }
            ledger.following.removeAll()
            // Clearing an explanation must not redispatch an old interruption.
            ledger.entries = ledger.entries.mapValues {
                var entry = HomeAgentLedger.Entry()
                entry.delivery = $0.delivery
                entry.deliveredTo = $0.deliveredTo
                return entry
            }
            homeEventLinks = nil
            ledger.settings.version += 1
        case .archive, .delete:
            guard let index = ledger.conversations.firstIndex(where: {
                $0.owner == device && $0.value.id == action.conversationID
            }) else { throw Abort(.conflict) }
            if action.action == .archive { ledger.conversations[index].value.archived = true }
            else { ledger.conversations.remove(at: index) }
        case .claim, .ask, .openTask:
            throw Abort(.badRequest)
        default:
            let source = try homeSource(action, device: device, now: now)
            guard var entry = ledger.entries[source.version], !entry.dismissed,
                  ledger.active(now), !ledger.settings.muted.contains(source.kind),
                  action.action == .resume || action.action == .unfollow || (entry.snoozedUntil ?? .distantPast) <= now else {
                throw Abort(.conflict)
            }
            switch action.action {
            case .delivered, .failed:
                guard entry.deliveredTo == device, entry.delivery == .claimed else { throw Abort(.conflict) }
                entry.delivery = action.action == .delivered ? .delivered : .failed
            case .read, .open:
                entry.read = true
            case .snooze, .follow:
                // Round trips through the existing ISO-8601 wire format lose
                // fractional seconds. Allow transport time for one-minute menus.
                guard let end = action.until, (55...2_592_000).contains(end.timeIntervalSince(now)) else {
                    throw Abort(.badRequest)
                }
                if action.action == .snooze { entry.snoozedUntil = end }
                else { ledger.following[source.id] = end }
            case .resume:
                guard entry.snoozedUntil != nil else { throw Abort(.conflict) }
                entry.snoozedUntil = nil
            case .unfollow:
                ledger.following[source.id] = nil
            case .dismiss:
                entry.dismissed = true
                ledger.following[source.id] = nil
            default: throw Abort(.badRequest)
            }
            ledger.entries[source.version] = entry
        }
        homeAgent = ledger
        revise()
    }
}

extension AidesService {
    func homeSnapshot(_ device: UUID, now: Date = .now) async throws -> HomeAgentSnapshot {
        try await store.snapshot().homeSnapshot(for: device, now: now)
    }

    func homeAction(_ action: HomeAgentAction, device: UUID, now: Date = .now) async throws -> HomeAgentSnapshot {
        if action.action == .open || action.action == .read {
            let state = await store.snapshot()
            let ledger = try state.homeLedger(action, device: device)
            if let version = action.version, ledger.entries[version]?.read == true {
                let result = try state.homeSnapshot(for: device, now: now)
                guard result.items.contains(where: { $0.id == action.itemID && $0.version == version }) else {
                    throw Abort(.conflict)
                }
                return result
            }
        }
        if action.action == .openTask {
            let state = await store.snapshot()
            let ledger = try state.homeLedger(action, device: device)
            let result = try state.homeSnapshot(for: device, now: now)
            guard ledger.settings.enabled, let ref = action.task,
                  let conversation = result.conversations.first(where: { $0.id == action.conversationID }),
                  conversation.turns.contains(where: { $0.tasks?.contains(ref) == true }),
                  state.homeOverviewValid([ref], device: device, now: now) else { throw Abort(.conflict) }
            return result
        }
        if action.action == .ask { return try await homeReply(action, device: device, now: now) }
        try await store.update { state in
            try state.applyHomeAction(action, device: device, now: now)
        }
        return try await homeSnapshot(device, now: now)
    }

    func homeClaim(_ action: HomeAgentAction, device: UUID, now instant: Date? = nil) async throws -> HomeAgentClaim {
        guard action.action == .claim else { throw Abort(.badRequest) }
        let before = await store.snapshot()
        let now = instant ?? .now
        let settings = try before.homeLedger(action, device: device)
        let target = try before.homeSource(action, device: device, now: now)
        guard settings.eligible(target, for: device, now: now) else { return .init(granted: false) }
        return try await store.update { state in
            var ledger = try state.homeLedger(action, device: device)
            // The host can sleep or queue behind another transaction between
            // preflight and admission. Sample the clock at the actual grant.
            let source = try state.homeSource(action, device: device, now: instant ?? .now)
            let admitted = instant ?? Date.now
            guard ledger.eligible(source, for: device, now: admitted) else { return .init(granted: false) }
            ledger.entries[source.version]?.deliveredTo = device
            ledger.entries[source.version]?.delivery = .claimed
            ledger.claims.append(admitted)
            state.homeAgent = ledger
            state.revise()
            return .init(granted: true)
        }
    }
}

import AidesCore
import Foundation
import Vapor

func registerHomeLinkRoutes(_ api: RoutesBuilder, service: AidesService) {
    let events = api.grouped("home", "events")
    events.post("search") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.homeEvents(decode(HomeEventSearch.self, request), device: device))
    }
    events.post("link") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.linkHomeEvent(decode(HomeEventChange.self, request), device: device))
    }
}

private extension ServerState {
    func pendingEventTarget(_ target: HomeEventReference, for device: UUID) throws -> Run {
        try requirePairedDevice(device)
        guard target.workspace == workspaceID, let run = runs.first(where: { $0.id == target.task }),
              homeEventReference(run, sequence: target.sequence, for: device) == target
        else { throw Abort(.conflict) }
        return run
    }

    func checkEventSequence(_ target: HomeEventReference, tx: StoreTransaction) throws {
        guard let event = try TaskLedger(tx).summary(target.task)?.display,
              event.status == .waiting, event.workspaceID == target.workspace, event.taskID == target.task,
              event.attemptID == context.requests[target.task]?.attemptID, event.sequence == target.sequence
        else { throw Abort(.conflict) }
    }
}

extension AidesService {
    func homeEvents(_ search: HomeEventSearch, device: UUID) async throws -> HomeEventPage {
        let target = search.target
        let (before, draft) = try await store.inspect { state, tx in
            let run = try state.pendingEventTarget(target, for: device)
            try state.checkEventSequence(target, tx: tx)
            guard let chat = state.app.chats.first(where: { $0.id == run.chatID }) else { throw Abort(.conflict) }
            return (state, OptionsRequest(chat))
        }
        // The user explicitly submitted a query. Only the host's record
        // adapter is eligible. No external calendar or account is contacted.
        let input = WorkspaceSearchRequest(workspace: target.workspace, draft: draft, query: search.query,
                                           kind: .record, cursor: search.cursor, limit: 40)
        let registry = ComponentRegistry(workspace: host.directory)
        let page = try await OperationGateway(registry: registry).searchWorkspace(
            input, caller: .page(device: device, draft: draft), in: before.homeCalendarSearchScope())
        return try await store.inspect { state, tx in
            _ = try state.pendingEventTarget(target, for: device)
            try state.checkEventSequence(target, tx: tx)
            let events: [HomeEventChoice] = page.hits.compactMap { hit in
                guard let link = try? HomeEventLink(hit.source, target: target, actor: device, state: state),
                      let calendar = state.components.datasets[link.dataset]?.name else { return nil }
                return HomeEventChoice(source: hit.source, title: hit.title, calendar: calendar, startsAt: link.date)
            }
            return HomeEventPage(events: events, nextCursor: page.nextCursor)
        }
    }

    func linkHomeEvent(_ change: HomeEventChange, device: UUID) async throws -> HomeEventReference {
        let target = change.target
        return try await store.checkedUpdate(check: { state, tx in
            try state.checkEventSequence(target, tx: tx)
        }) { state in
            let run = try state.pendingEventTarget(target, for: device)
            switch change.change {
            case .link(let source):
                guard target.linked == nil,
                      let link = try? HomeEventLink(source, target: target, actor: device, state: state)
                else { throw Abort(.conflict) }
                if state.homeEventLinks == nil { state.homeEventLinks = [:] }
                state.homeEventLinks?[run.id] = link
            case .unlink:
                guard target.linked != nil else { throw Abort(.conflict) }
                state.homeEventLinks?[run.id] = nil
            }
            state.revise()
            guard let current = state.homeEventReference(run, sequence: target.sequence, for: device)
            else { throw Abort(.conflict) }
            return current
        }
    }
}

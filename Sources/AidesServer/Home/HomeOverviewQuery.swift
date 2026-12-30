import AidesCore
import Foundation
import Vapor

struct HomeOverviewRow: Sendable {
    let item: HomeAgentItem?
    let task: HomeOverviewTask?
    var eventZone: TimeZone?
}

struct HomeOverviewPage: Sendable {
    enum Focus: Sendable { case general, detail, progress }
    static let limit = 8
    let focus: Focus
    var rows: [HomeOverviewRow]
    var totalMatches: Int?
    var scope: HomeOverviewScope?
    var scopeEpochs: [ContextScope: UUID] = [:]
    var aggregateTasks: [UUID: Int] = [:]
    var restrictions: HomeSearchRestrictions?
    var preceding: HomeOverviewCursor?

    init(_ focus: Focus, rows: [HomeOverviewRow] = []) {
        self.focus = focus
        self.rows = rows
    }
}

extension ServerState {
    /// Only the exact item selected by the caller may contribute a row.
    /// Follow the checked link for its time zone, never for event content.
    func homeSelectedItem(_ item: HomeAgentItem, device: UUID, now: Date) -> HomeOverviewPage {
        let task = item.taskID.flatMap { homeRunOffset($0) }.flatMap {
            homeOverviewTask(at: $0, device: device, now: now)
        }
        var row = HomeOverviewRow(item: item, task: task)
        if item.kind == .meeting, let id = item.taskID,
           let link = homeEventLinks?[id], link.receipt == item.receiptID, link.visible(to: device),
           let checked = try? link.checked(task: id, in: self, now: now),
           checked.originalDate == item.previousEventDate, checked.date == item.eventDate,
           let dataset = components.datasets[checked.dataset],
           let events = dataset.records["events"], events.indices.contains(checked.offset),
           let zone = events[checked.offset]["timeZone"]?.stringValue {
            // Use only the zone of the verified event, never its title or body.
            row.eventZone = TimeZone(identifier: zone)
        }
        return .init(.detail, rows: [row])
    }

    /// Use the recorded prefix, never a client offset. Rebuild the whole
    /// ordered authorization proof, including undisplayed rows, before use.
    func homeNextPage(_ record: HomeAgentLedger.Conversation, device: UUID, now: Date) throws -> HomeOverviewPage {
        guard record.owner == device, let list = record.editableList, record.hasMore(list),
              let query = list.cursor.restrictions else { throw Abort(.conflict) }
        let pins = record.value.turns[list.cursor.search...list.cursor.page].flatMap { $0.tasks ?? [] }
        var page = try verifiedHomePage(query, device: device, now: now, previous: nil, skipping: pins)
        guard page.scope == list.scope, !page.rows.isEmpty,
              record.totals?[list.scope.digest]?.tasks == Set(page.aggregateTasks.keys) else { throw Abort(.conflict) }
        page.preceding = list.cursor
        return page
    }

    /// This scan has no text input. A replacement can have disjoint membership.
    /// Revalidate the prior ordered set and the new one against the same snapshot.
    func homeReviewedPage(_ query: HomeSearchRestrictions, device: UUID, now: Date,
                          previous: (HomeSearchRestrictions, HomeOverviewScope)? = nil) throws -> HomeOverviewPage {
        try verifiedHomePage(query, device: device, now: now, previous: previous, skipping: [])
    }

    private func verifiedHomePage(_ query: HomeSearchRestrictions, device: UUID, now: Date,
                                  previous: (HomeSearchRestrictions, HomeOverviewScope)?,
                                  skipping pins: [HomeAgentTaskReference]) throws -> HomeOverviewPage {
        try requirePairedDevice(device)
        for filter in [query, previous?.0].compactMap({ $0 }) {
            guard filter.editable else { throw Abort(.conflict) }
            if let origin = filter.origin { try requirePairedDevice(origin) }
            if let target = filter.assignedTarget { try requirePairedDevice(target) }
        }
        var chats = [UUID: Int]()
        for i in app.chats.indices { chats[app.chats[i].id] = i }
        var page = HomeOverviewPage(.progress)
        page.restrictions = query
        var old = [String](), new = [String]()
        func accepts(_ filter: HomeSearchRestrictions, _ run: Run) -> Bool {
            filter.accepts(run, request: context.requests[run.id])
        }
        let candidates = runs.indices.filter { i in
            accepts(query, runs[i]) || previous.map { accepts($0.0, runs[i]) } == true
        }.sorted { a, b in
            runs[a].updatedAt == runs[b].updatedAt ? a > b : runs[a].updatedAt > runs[b].updatedAt
        }
        for offset in candidates {
            let run = runs[offset]
            guard let index = chats[run.chatID],
                  let task = homeOverviewTask(at: offset, device: device, now: now, chatIndex: index) else { continue }
            // Match the original ordered digest for task rows without items.
            let key = "/" + task.reference.version + "/" + task.authorization
            if let previous, accepts(previous.0, run) { old.append(key) }
            guard accepts(query, run) else { continue }
            new.append(key)
            page.aggregateTasks[run.id] = offset
            if new.count <= pins.count {
                guard pins[new.count - 1] == task.reference else { throw Abort(.conflict) }
            } else if page.rows.count < HomeOverviewPage.limit {
                page.rows.append(.init(item: nil, task: task))
            }
        }
        func proof(_ keys: [String]) -> HomeOverviewScope {
            .init(digest: Host.digest(keys.joined(separator: "|")), partial: keys.count > HomeOverviewPage.limit)
        }
        if let previous, proof(old) != previous.1 { throw Abort(.conflict) }
        page.scope = proof(new)
        page.totalMatches = new.count
        page.scopeEpochs = homeSourceEpochs(Array(page.aggregateTasks.keys))
        return page
    }
}

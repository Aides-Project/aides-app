import AidesCore
import Foundation
import Vapor

/// Persist only stable routing evidence. Re-read any display text at delivery.
struct NoticePlan: Codable, Sendable {
    struct Item:Codable,Sendable {
        let id:UUID
        let record:String
        let version:Int
        let due:Int
        var status:String
    }
    let descriptor:CJ
    let time:String
    let preview:Bool
    var since:Int
    // This is only the receiver's most recent OS status, never an authority.
    var permission:String?
    var revision:Int?
    var next:Int?
    var items:[Item] = []
    var summary:String { items.last?.status ?? "ready" }

    init(_ p:CJ, grant:ComponentBinding, state:ServerState, now:Date) throws {
        guard let connector = state.installed?[grant.component]?.definition(grant),
              let n = connector["notices"]?.list.first(where: { $0["id"] == p["notice"] }),
              let operation = connector["operations"]?.list.first(where: { $0["id"] == p["operation"] }),
              let e = operation["execution"], e["adapter"]?.text == "storage", e["action"]?.text == "list",
              e["collection"] == n["collection"], e["slot"] == n["slot"] || (e["slot"] == nil && connector["datasets"]?.list.count == 1),
              let time = p["time"]?.text, time.wholeMatch(of:/([01][0-9]|2[0-3]):[0-5][0-9]/) != nil
        else { throw Abort(.forbidden) }
        descriptor = n
        self.time = time
        preview = p["preview"] == .bool(true)
        since = Int(now.timeIntervalSince1970)
        let access = try state.storageAccess(grant,execution:e)
        if let fields = access.projection {
            let used = ["dateField","timeField","zoneField","titleField"].compactMap { n[$0]?.text }
            guard fields.isSuperset(of: used + ["id","version"]), fields.isSuperset(of:(n["when"]?.objectValue ?? [:]).keys) else {
                throw Abort(.forbidden)
            }
        }
    }

    mutating func reset(at now:Date) {
        since = Int(now.timeIntervalSince1970)
        permission = nil
        revision = nil
        next = nil
        items.removeAll()
    }

    var execution:CJ {
        .object(["action":.string("list"),"slot":descriptor["slot"] ?? .null,"collection":descriptor["collection"] ?? .null])
    }

    static func date(day:String, time:String, zone:String) -> Int? {
        guard let tz = TimeZone(identifier:zone), day.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              time.wholeMatch(of:/([01][0-9]|2[0-3]):[0-5][0-9]/) != nil else { return nil }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = tz
        let parts = day.split(separator:"-").compactMap { Int($0) }
        let match = DateComponents(year:parts[0],month:parts[1],day:parts[2],hour:Int(time.prefix(2)),minute:Int(time.suffix(2)),second:0)
        guard let probe = calendar.date(from:match),
              let date = calendar.nextDate(after:probe.addingTimeInterval(-86400),matching:match,matchingPolicy:.strict,repeatedTimePolicy:.first)
        else { return nil }
        return Int(date.timeIntervalSince1970)
    }

    func due(_ row:CJ, zone:String) -> Int? {
        for (key,value) in descriptor["when"]?.objectValue ?? [:] where row[key] != value { return nil }
        guard let date = row[descriptor["dateField"]?.text ?? ""]?.stringValue else { return nil }
        let at = descriptor["timeField"].flatMap { row[$0.text]?.stringValue } ?? time
        let tz = descriptor["zoneField"].flatMap { row[$0.text]?.stringValue } ?? zone
        return Self.date(day:date,time:at,zone:tz)
    }

    func current(_ item:Item, state:ServerState, rule:AutomationRule, now:Int) throws -> CJ {
        try rule.validate(state)
        guard item.due >= since, item.due <= now, now-item.due < 86400 else { throw Abort(.gone) }
        let row = try state.grantedRecord(state.activeBinding(rule.binding),slot:descriptor["slot"]?.text,
            collection:descriptor.field("collection"),id:item.record,version:item.version)
        guard due(row,zone:rule.timeZone) == item.due else { throw Abort(.gone) }
        return row
    }
}

extension ServerState {
    func preventDuplicatePlan(_ rule:AutomationRule) throws {
        guard rule.notification != nil || rule.network == true else { return }
        for raw in components.rules.values where raw["enabled"] == .bool(true) && raw["binding"]?.uuid == rule.binding {
            let prior = try automation(raw)
            guard prior.id != rule.id else { continue }
            if let plan = rule.notification, prior.notification?.descriptor == plan.descriptor { throw Abort(.conflict) }
            if rule.network == true && prior.operation == rule.operation && prior.input == rule.input { throw Abort(.conflict) }
        }
    }

    func noticeDue(_ rule:AutomationRule, now:Int) -> Bool {
        guard let plan = rule.notification, rule.enabled, componentsEnabled(rule.area), connectionEnabled(for: rule.binding) else { return false }
        guard (try? rule.validate(self)) != nil, let grant = try? activeBinding(rule.binding),
              let dataset = try? grantedDataset(grant,execution:plan.execution) else { return true }
        return plan.revision != dataset.revision || (plan.next ?? Int.max) <= now ||
            plan.items.contains { $0.status == "offline" && now-$0.due >= 3600 }
    }

    mutating func advanceNotices(_ id:UUID, now:Int) throws {
        guard let raw = components.rules[id], var rule = try? automation(raw), var plan = rule.notification,
              noticeDue(rule,now:now) else { return }
        do {
            try rule.validate(self)
            let grant = try activeBinding(rule.binding)
            let access = try storageAccess(grant,execution:plan.execution)
            plan.revision = access.dataset.revision
            plan.next = nil
            for i in plan.items.indices {
                let item = plan.items[i]
                if item.status == "offline", now >= item.due, now-item.due < 3600 {
                    // A title edit before pickup supersedes the queued event even at the budget limit.
                    // Never reissue an event that a client may already have displayed.
                    var lookup = plan.execution.objectValue ?? [:]
                    lookup["action"] = .string("get")
                    let match = try? access.dataset.query(.object(lookup),input:.object(["id":.string(item.record)]),
                        projection:access.projection)
                    if let row = match?["item"], let version = row["version"]?.intValue, version > item.version,
                       plan.due(row,zone:rule.timeZone) == item.due {
                        plan.items[i] = .init(id:UUID(),record:item.record,version:version,due:item.due,status:"offline")
                        continue
                    }
                }
                if (try? plan.current(item,state:self,rule:rule,now:now)) == nil { plan.items[i].status = "expired" }
                else if item.status == "offline" && now-item.due >= 3600 { plan.items[i].status = "missed" }
            }
            var offset = 0
            while rule.spent < rule.budget {
                let result = try access.dataset.query(plan.execution,input:.object(["offset":.int(offset),"limit":.int(500),
                    "revision":.int(access.dataset.revision)]),projection:access.projection)
                let rows = result["items"]?.list ?? []
                for row in rows where rule.spent < rule.budget {
                    guard let key = row["id"]?.stringValue, let version = row["version"]?.intValue,
                          let due = plan.due(row,zone:rule.timeZone), due >= plan.since else { continue }
                    if due > now { plan.next = min(plan.next ?? due,due); continue }
                    guard !plan.items.contains(where: { $0.record == key && $0.due == due }) else { continue }
                    plan.items.append(.init(id:UUID(),record:key,version:version,due:due,status:now-due < 3600 ? "offline" : "missed"))
                    rule.spent += 1
                }
                guard rows.count == 500, result["partial"] == .bool(true) else { break }
                offset += rows.count
            }
            rule.status = rule.spent >= rule.budget ? .exhausted : .ready
            rule.notification = plan
        } catch {
            rule.notification = nil
            rule.enabled = false
            rule.status = .revoked
        }
        components.rules[id] = try .encoding(rule)
        automationChanged()
    }

    /// A paired client claims once. Losing the acknowledgement never resends.
    mutating func notices(_ p:CJ, device:UUID, now:Int) throws -> CJ {
        try requirePairedDevice(device)
        guard p["workspace"]?.uuid == workspaceID else { throw Abort(.conflict) }
        let action = try p.field("action")
        let permission = p["permission"]?.stringValue
        if action == "noticePermission" || p["permission"] != nil {
            guard let permission, ["authorized","denied","notDetermined","unavailable"].contains(permission)
            else { throw Abort(.badRequest) }
        }
        var subscribed = false
        var permissionChanged = false
        var items = [CJ]()
        var active = [CJ]()
        for (id,raw) in components.rules where (raw["recipient"]?.uuid ?? raw["device"]?.uuid) == device && raw["notification"] != nil {
            guard var rule = try? automation(raw), var plan = rule.notification, rule.notificationDevice == device,
                  (try? rule.validate(self)) != nil else { continue }
            subscribed = true
            // Only the receiving device may report its own OS state. Never
            // claim a pending notice while permission is still unavailable.
            if permission != nil && plan.permission != permission {
                if action == "noticePermission" {
                    plan.permission = permission
                    rule.notification = plan
                    components.rules[id] = try .encoding(rule)
                    automationChanged()
                } else { permissionChanged = true }
            }
            if action == "noticePermission" { continue }
            let canClaim = permission == "authorized" || (permission == nil && device == rule.device)
            var changed = false
            for i in plan.items.indices {
                let item = plan.items[i]
                guard ["offline","claimed","delivered","denied","failed"].contains(item.status),
                      let row = try? plan.current(item,state:self,rule:rule,now:now) else { continue }
                if action == "notices", p["confirm"]?.uuid == item.id, canClaim,
                   item.status == "claimed", now - item.due < 3600 {
                    return .object(["confirmed":.bool(true)])
                }
                active.append(.id(item.id))
                if action == "openNotice" && p["event"]?.uuid == item.id {
                    guard item.status == "delivered" || item.status == "claimed" else { throw Abort(.gone) }
                    // Never guess between two pages configured against the same grant.
                    let candidates = (bindings ?? []).filter { page in
                        page.kind == .view && page.projects.isEmpty && page.area == rule.area &&
                        (try? activeBinding(page.id)) != nil && (try? pageConnector(page).id) == rule.binding &&
                        installed?[page.component]?.definition(page)?["dataSources"]?.list.contains(where: {
                            $0["operation"]?.text == rule.operation
                        }) == true
                    }
                    guard candidates.count == 1, let page = candidates.first else { throw Abort(.gone) }
                    return .object(["area":.id(rule.area),"view":.id(page.id),"record":.string(item.record),
                                    "operation":.string(rule.operation),"recordVersion":.int(item.version)])
                }
                if action == "noticeReceipt", p["event"]?.uuid == item.id, item.status == "claimed",
                   let status = p["status"]?.text, ["denied","failed","delivered"].contains(status) {
                    plan.items[i].status = status
                    changed = true
                }
                if action == "notices", canClaim, p["confirm"] == nil,
                   item.status == "offline", now-item.due < 3600, items.count < 16 {
                    let title = plan.preview ? String((row[plan.descriptor["titleField"]?.text ?? ""]?.text ?? "").prefix(140)) : ""
                    items.append(.object(["event":.id(item.id),"title":.string(title)]))
                    plan.items[i].status = "claimed"
                    changed = true
                }
            }
            if changed {
                rule.notification = plan
                components.rules[id] = try .encoding(rule)
                automationChanged()
            }
        }
        if action == "openNotice" { throw Abort(.gone) }
        return .object(["items":.array(items),"active":.array(active),"subscribed":.bool(subscribed),
                        "permissionChanged":.bool(permissionChanged)])
    }
}

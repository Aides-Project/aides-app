import AidesCore
import Foundation
import Observation

/// The user chooses one occurrence. Retain just the fields needed to check
/// that occurrence again. Only the title can cross to the other list.
struct CalendarReminderSelection: Equatable {
    let id: String
    let revision: String
    let start: String
    let title: String

    init?(detail: ComponentJSON, row: ComponentJSON) {
        id = detail.text("id")
        revision = detail.text("revision")
        start = detail.text("start")
        title = detail.text("title")
        guard [id, revision].allSatisfy({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }),
              ["id", "revision", "start", "title"].allSatisfy({ detail[$0] == row[$0] }),
              (try? EventSchedule.instant(start)) != nil,
              !title.trimmed.isEmpty, title.utf8.count <= 512,
              title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              detail["alarms"]?.arrayValue != nil, detail["otherAlarms"]?.boolValue != nil
        else { return nil }
    }

    var lookup: ComponentJSON { .object(["id": .string(id), "start": .string(start)]) }
    var copy: ComponentJSON { .object(["title": .string(title)]) }

    func verified(_ data: ComponentJSON) -> Bool {
        guard data["source"] == .string("apple.reminders"), data["notificationOwner"] == .string("system"),
              data.items("items").count == 1, let item = data.items("items").first,
              item["title"] == .string(title), item["status"] == .string("pending"),
              item["simple"] == .bool(true), item["complex"] == .bool(false),
              item["frequency"] == .string("none"), item["minutesBefore"] == .number(-1)
        else { return false }
        return ["date", "time", "zone", "alarm"].allSatisfy { item[$0] == .string("") }
    }
}

struct CalendarReminderTarget: Identifiable, Equatable {
    let workspace: UUID
    let epoch: UUID
    let source: ComponentJSON
    let sourceLink: ComponentJSON
    let sourceDevice: UUID
    let sourceGeneration: String
    let page: ComponentJSON
    let link: ComponentJSON
    let device: UUID
    let generation: String
    var id: String { page.fieldID }
}

extension ComponentClient {
    func calendarReminderTargets(from source: ComponentJSON) -> [CalendarReminderTarget] {
        guard source.text("entry") == "systemcalendar", selectionMayRetain(from: source),
              let workspace = UUID(uuidString: catalog?.text("workspaceID") ?? ""),
              let (origin, original) = handoffLink(source),
              let device = handoffDevice(source, origin, profile: "apple.calendar", operation: "get")
        else { return [] }
        return pages("view").compactMap { page in
            guard page["installation"] != source["installation"], page.text("entry") == "apple-reminders",
                  let (link, generation) = handoffLink(page), selectionConnector(for: page) == link,
                  let target = handoffDevice(page, link, profile: "apple.reminders", operation: "create")
            else { return nil }
            return CalendarReminderTarget(workspace: workspace, epoch: epoch, source: source,
                sourceLink: origin, sourceDevice: device, sourceGeneration: original,
                page: page, link: link, device: target, generation: generation)
        }
    }
}

@MainActor @Observable
final class CalendarReminderDelivery: Identifiable {
    let id = UUID()
    let target: CalendarReminderTarget
    let selection: CalendarReminderSelection
    private let client: ComponentClient
    private let online: () -> Bool
    private(set) var busy = false
    private(set) var waiting: ComponentJSON?
    private(set) var message: String?
    private(set) var saved = false
    private(set) var submitted = false
    private var closed = false
    private var unknown: String { L10n.text("Stopped. Check the result before retrying.") }

    init(_ target: CalendarReminderTarget, selection: CalendarReminderSelection,
         client: ComponentClient, online: @escaping () -> Bool) {
        self.target = target
        self.selection = selection
        self.client = client
        self.online = online
    }

    var current: Bool {
        !closed && online() && client.epoch == target.epoch &&
            client.calendarReminderTargets(from: target.source).contains(target)
    }

    func close() {
        closed = true
        waiting = nil
    }

    private func check() throws {
        try Task.checkCancellation()
        guard current else { throw AppleFailure.revoked }
    }

    func review() async {
        guard !busy, current, !submitted, message == nil else { return }
        busy = true
        defer { busy = false }
        do {
            let page = try await client.pageRequest("page", binding: target.page)
            try check()
            guard page["page"]?.items("actions").contains(where: {
                $0.fieldID == "create" && $0.text("operation") == "create" &&
                    $0["input"]?["title"] == .string("$state.new-title")
            }) == true else { throw AppleFailure.unsupported }
            let response = try await client.pageRequest("invoke", binding: target.source, fields: [
                "source": .string("details"), "operation": .string("get"), "input": selection.lookup,
                "readOnly": .bool(false), "requestID": .string(UUID().uuidString)
            ])
            try check()
            if let notice = response.appleGatewayNotice { message = notice; return }
            guard response.text("status") == "ok", let detail = response["data"],
                  CalendarReminderSelection(detail: detail, row: detail) == selection
            else { throw AppleFailure.conflict }
            await client.refresh(force: true)
            try check()
            let key = ComponentJSON.string(id.uuidString)
            let fields = try client.selectionFields(target.source, [
                "source": .string("create"), "operation": .string("create"), "input": selection.copy,
                "readOnly": .bool(false), "requestID": key
            ])
            submitted = true
            let pending = try await client.pageRequest("invoke", binding: target.page, fields: fields)
            try check()
            guard pending.text("status") == "waiting", pending["approval"] == key,
                  pending["review"]?.text("operation") == "create", !pending.text("summary").isEmpty,
                  UUID(uuidString: pending.text("executionDevice")) == target.device
            else { message = pending.pickupNotice ?? unknown; return }
            waiting = pending
        } catch let failure as AppleFailure {
            message = submitted ? unknown : AppleSourceAvailability.message(failure)
        } catch {
            message = submitted ? unknown : L10n.text("Reload before saving.")
        }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) async {
        guard current, !busy, waiting == pending else { return }
        waiting = nil
        busy = true
        defer { busy = false }
        do {
            let reply = try await client.pageRequest("approve", binding: target.page, fields: [
                "approval": .string(id.uuidString), "allow": .bool(allow)
            ])
            complete(reply, approved: allow)
        } catch { message = unknown }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard let reply = await client.pickup(pending, binding: target.page, visible: {
            self.current && self.waiting == pending
        }, interval: interval), waiting == pending else { return }
        waiting = nil
        complete(reply, approved: true)
    }

    private func complete(_ reply: ComponentJSON, approved: Bool) {
        guard current else { return }
        if approved, reply.text("status") == "ok", let data = reply["data"], selection.verified(data) {
            saved = true
            message = L10n.text("Reminder saved without a date or alert.")
        } else { message = reply.pickupNotice ?? unknown }
    }
}

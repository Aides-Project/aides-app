import AidesCore
import Foundation
import Observation

/// Selection and the change it authorizes live only for this grant and page.
/// No read runs at mount, on language changes or when a text field changes.
@MainActor @Observable
final class ComponentContactSession {
    typealias Action = ComponentContactAction
    let client: ComponentClient
    let binding: ComponentJSON
    let source: ComponentJSON
    let page: ComponentPage
    let epoch: UUID
    private let generation: ComponentJSON?
    private let connected: () -> Bool
    private let allowed: Set<Action>
    private(set) var creating = false
    private(set) var query = ""
    private(set) var draft = [String: String]()
    private(set) var contact: ComponentJSON? {
        didSet { if contact == nil { matches = nil; position = nil } }
    }
    private(set) var position: Int?
    private var matches: ComponentActionForm?
    private(set) var field: ContactField?
    private(set) var selected: ComponentJSON?
    private(set) var editing: Action?
    private(set) var form = ComponentActionForm()
    private(set) var waiting: ComponentJSON?
    private(set) var message: String?
    private(set) var verified = false
    private(set) var uncertain = false
    private(set) var busy = false
    private var closed = false
    private var work: Task<Void, Never>?

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         connected: @escaping () -> Bool) throws {
        guard let source = client.contactSource(for: binding), page.sources.isEmpty, page.editor == nil,
              let device = source["apple"]?.text("device"), UUID(uuidString: device) != nil else {
            throw ComponentPage.Invalid.unsupported
        }
        self.client = client
        self.binding = binding
        self.source = source
        self.page = page
        self.epoch = client.epoch
        self.generation = client.installations.first { $0["id"] == binding["installation"] }?["generation"]
        self.connected = connected
        allowed = Set(Action.allCases.filter { $0.enabled(in: page, binding: binding, client: client) })
        guard allowed.contains(.search) || allowed.contains(.duplicates) else {
            throw ComponentPagePresentation.ReviewRequired()
        }
        creating = !allowed.contains(.search)
    }

    var current: Bool {
        !closed && connected() && client.epoch == epoch && client.areaEnabled &&
        client.bindings.contains(binding) && client.contactSource(for: binding) == source &&
        client.catalog?.strings("unavailablePages").contains(binding.fieldID) == false &&
        client.installations.contains {
            $0["id"] == binding["installation"] && $0["generation"] == generation &&
            $0.canJoinArea && client.isMember($0)
        } &&
        !client.pagePresentation(binding).needsReview
    }
    var locked: Bool { busy || waiting != nil || uncertain || !current }
    func permits(_ action: Action) -> Bool { allowed.contains(action) }
    func label(_ key: String) -> String { page.localize("@l10n:ui.contacts." + key) }

    var result: ComponentJSON? { form.result }
    var rows: [ComponentJSON] { result?.items("items") ?? [] }
    var offset: Int { form.fields["offset"]?.intValue ?? 0 }
    var next: Int? {
        guard let result, result.flag("hasMore"), let n = result["next"]?.intValue, n <= 10_000 else { return nil }
        return n
    }
    var address: ContactAddressSelection? {
        guard current, field == .email, editing == nil, let result, let selected else { return nil }
        return ContactAddressSelection(details: result, selected: selected, offset: offset)
    }

    private func clearDetails() {
        form = ComponentActionForm()
        selected = nil
        editing = nil
        draft = [:]
        message = nil
        verified = false
    }

    func reset(creating: Bool) {
        guard !locked, permits(creating ? .duplicates : .search) else { return }
        clearDetails()
        self.creating = creating
        contact = nil
        field = nil
        query = ""
    }

    func close() {
        closed = true
        work?.cancel()
        waiting = nil
        clearDetails()
        contact = nil
        field = nil
        query = ""
    }

    func type(_ key: String, _ value: String) {
        guard !locked else { return }
        if key == "query", contact == nil, !creating, query != value {
            clearDetails()
            query = value
        } else if creating ? Action.draft.contains(key) :
                    editing == .rename ? Action.names.contains(key) : editing != nil && key == "value" {
            guard draft[key] != value else { return }
            draft[key] = value
            if creating { form = ComponentActionForm() }
            message = nil
            verified = false
        }
    }

    func back() {
        guard !locked, contact != nil else { return }
        let previous = matches
        reset(creating: previous == nil || !permits(.search))
        if let previous {
            form = previous
            query = previous.fields.text("query")
        }
    }

    func choose(_ row: ComponentJSON) {
        guard !locked, let index = rows.firstIndex(of: row) else { return }
        if field == nil, permits(.get) {
            // Distinguish identical names without exposing raw identifiers.
            position = offset + index + 1
            if !creating { matches = form }
            clearDetails()
            creating = false
            contact = row
        } else if field != nil {
            edit(nil)
            selected = row
        }
    }

    func edit(_ mode: Action?) {
        guard !locked, let field, let contact, result != nil else { return }
        if let mode {
            guard permits(mode), mode.operation == "update",
                  (mode == .rename) == (field == .name), mode != .replace || selected != nil else { return }
        }
        if mode == .append { selected = nil }
        editing = mode
        draft = [:]
        if mode == .rename {
            for key in Action.names { draft[key] = contact.text(key) }
        }
        if mode == .replace { draft["value"] = selected?.text("value") }
    }

    func read(_ field: ContactField) {
        guard !locked, permits(.get), contact != nil else { return }
        self.field = field
        readPage(0)
    }

    func readPage(_ start: Int = 0) {
        guard !locked, start == 0 || start == next || start == max(offset - 20, 0) else { return }
        var fields: ComponentJSON = .object(["offset": .number(Double(start))])
        let action: Action
        if let contact, let field {
            action = .get
            fields = fields.updating("id", contact["id"]).updating("field", .string(field.rawValue))
            clearDetails()
        } else if creating {
            guard validDraft else { message = L10n.text("Complete the required fields first."); return }
            action = .duplicates
            for key in Action.draft { fields = fields.updating(key, .string(draft[key] ?? "")) }
            fields = fields.updating("separate", .bool(false))
        } else {
            guard contact == nil, !query.trimmed.isEmpty, query.utf8.count <= 128 else { return }
            action = .search
            fields = fields.updating("query", .string(query))
        }
        let prior = start > 0 ? result?["review"] : nil
        form = ComponentActionForm()
        form.fields = fields
        submit(action, prior: prior)
    }

    var validDraft: Bool {
        let names = Action.names.map { draft[$0] ?? "" }
        guard names.contains(where: { !$0.trimmed.isEmpty }),
              zip(names, [128, 128, 256]).allSatisfy({ $0.utf8.count <= $1 && ($0.isEmpty || !$0.trimmed.isEmpty) })
        else { return false }
        if let email = draft["email"], !email.isEmpty, !ContactDraft.validEmail(email) { return false }
        if let phone = draft["phone"], !phone.isEmpty, !ContactDraft.validPhone(phone) { return false }
        return true
    }

    var creation: Action? {
        guard creating, form.actionID == "duplicates", let result, !result.flag("hasMore"),
              let duplicate = result["hasDuplicates"]?.boolValue else { return nil }
        return duplicate ? .separate : .create
    }

    func create(_ action: Action) {
        guard !locked, creation == action, validDraft else { return }
        // Keep the exact reviewed fields. begin() consumes the one-use review.
        submit(action)
    }

    var update: ComponentJSON? {
        guard let contact, let field, let editing, let result, let revision = result["revision"] else { return nil }
        var fields: ComponentJSON = .object(["id": .string(contact.fieldID), "revision": revision,
            "selectedName": .string(contact.text("name")), "field": .string(field.rawValue)])
        if editing == .rename {
            guard validDraft else { return nil }
            var changed = false
            for key in Action.names {
                let value = draft[key] ?? "", old = contact.text(key)
                guard value == old || !value.trimmed.isEmpty else { return nil }
                fields = fields.updating(key, .string(value == old ? "" : value))
                changed = changed || value != old
            }
            return changed ? fields : nil
        }
        guard let value = draft["value"],
              field == .email ? ContactDraft.validEmail(value) : ContactDraft.validPhone(value) else { return nil }
        if editing == .replace {
            guard let selected, rows.contains(selected), selected.text("value") != value else { return nil }
            fields = fields.updating("entry", selected["id"]).updating("previous", selected["value"])
        }
        return fields.updating("value", .string(value))
    }

    func save() {
        guard !locked, let editing, let update else { return }
        form.fields = update
        submit(editing)
    }

    private func submit(_ action: Action, prior: ComponentJSON? = nil) {
        guard !locked, permits(action), let definition = page.action(action.rawValue),
              let input = try? form.begin(definition, row: .null, data: [:], page: page)
        else { return }
        let id = ComponentJSON.string(UUID().uuidString)
        launch(action, prior: prior) {
            let response = try await self.client.pageRequest("invoke", binding: self.binding, fields: [
                "operation": .string(action.operation), "source": .string(action.rawValue),
                "readOnly": .bool(false), "input": input, "requestID": id
            ])
            if action.writes && response.text("status") == "waiting" {
                guard response["approval"] == id, !response.text("summary").isEmpty,
                      response["executionDevice"] == self.source["apple"]?["device"],
                      response["review"]?.text("operation") == action.operation else { throw ServerError.invalidResponse }
                if self.current { self.waiting = response }
                return nil
            }
            guard !action.writes || response.text("status") != "ok" else { throw ServerError.invalidResponse }
            return response
        }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) {
        guard current, pending == waiting, !busy, let id = pending["approval"],
              let action = form.actionID.flatMap(Action.init(rawValue:)) else { return }
        waiting = nil
        launch(action) {
            try await self.client.pageRequest("approve", binding: self.binding,
                fields: ["approval": id, "allow": .bool(allow)])
        }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard pending == waiting, let action = form.actionID.flatMap(Action.init(rawValue:)),
              let response = await client.pickup(pending, binding: binding, visible: {
                  self.current && self.waiting == pending
              }, interval: interval), current, waiting == pending else { return }
        waiting = nil
        launch(action) { response }
    }

    private func launch(_ action: Action, prior: ComponentJSON? = nil,
                        request: @escaping @MainActor () async throws -> ComponentJSON?) {
        busy = true
        verified = false
        message = nil
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, action.enabled(in: page, binding: binding, client: client) else { close(); return }
                guard let response = try await request() else { return }
                guard current, !Task.isCancelled else { close(); return }
                if response.text("status") != "ok" || response["data"] == nil {
                    handleFailure(response, action: action)
                    return
                }
                try receive(response["data"] ?? .null, action: action, prior: prior)
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if case ServerError.response(let code, _) = error, [401, 403, 404].contains(code) {
                    close()
                    await client.refresh(force: true)
                } else if case ServerError.response(409, _) = error {
                    handleFailure(.object(["appleFailure": .string("conflict")]), action: action)
                } else {
                    handleFailure(.object(["status": .string(action.writes ? "unknown" : "failed")]), action: action)
                }
            }
        }
    }

    private func handleFailure(_ response: ComponentJSON, action: Action) {
        let failure = response.text("appleFailure")
        if ["unauthorized", "revoked", "offline", "locked", "headless"].contains(failure) ||
            (response.text("status") == "denied" && !action.writes) {
            clearDetails()
            query = ""
            contact = nil
            field = nil
            creating = !permits(.search)
        } else if contact != nil {
            // Keep the selected record only. A fresh read is required for a new revision.
            clearDetails()
        }
        form = ComponentActionForm()
        uncertain = action.writes && (response.text("status") == "unknown" || failure == "partial")
        message = failure == "conflict" ? label("conflict") :
            response.pickupNotice ?? L10n.text("Operation unavailable.")
    }

    private func receive(_ data: ComponentJSON, action: Action, prior: ComponentJSON?) throws {
        if action.writes {
            guard data.flag("verified"), let saved = data["contact"], !saved.fieldID.isEmpty,
                  action.operation != "update" || saved.fieldID == contact?.fieldID else { throw ServerError.invalidResponse }
            clearDetails()
            contact = nil
            field = nil
            query = ""
            creating = !permits(.search)
            verified = true
            return
        }
        guard let items = data["items"]?.arrayValue, items.count <= 20,
              Set(items.map(\.fieldID)).count == items.count, !items.contains(where: { $0.fieldID.isEmpty }),
              data["next"]?.intValue == offset + items.count, let more = data["hasMore"]?.boolValue,
              !more || items.count == 20 else { throw ServerError.invalidResponse }
        if action == .get {
            guard let row = data["contact"], row.fieldID == contact?.fieldID, !row.text("name").isEmpty,
                  !data.text("revision").isEmpty, data.text("field") == field?.rawValue,
                  field != .name || items.isEmpty, items.allSatisfy({ $0["value"]?.stringValue != nil })
            else { throw ServerError.invalidResponse }
            contact = row
        } else {
            guard items.allSatisfy({ !$0.text("name").isEmpty }) else { throw ServerError.invalidResponse }
            if action == .duplicates {
                guard !data.text("review").isEmpty, data["hasDuplicates"]?.boolValue == (!items.isEmpty || offset > 0)
                else { throw ServerError.invalidResponse }
                if let prior, data["review"] != prior {
                    handleFailure(.object(["appleFailure": .string("conflict")]), action: action)
                    return
                }
            }
        }
        form.result = data
    }
}

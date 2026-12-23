import AidesCore
import Foundation
import Observation

@MainActor @Observable
final class ComponentNoteSession {
    typealias Action = ComponentNoteAction
    let client: ComponentClient
    let binding: ComponentJSON
    let source: ComponentJSON
    let page: ComponentPage
    let handoff: SelectionHandoff?
    private let epoch: UUID
    private let workspace: ComponentJSON
    private let generation: ComponentJSON
    private let connected: () -> Bool
    private let actions: Set<Action>
    private(set) var query = ""
    private(set) var rows: [ComponentNoteSummary] = []
    private(set) var listing: Action?
    private(set) var offset = 0
    private(set) var next: Int?
    private(set) var selected: ComponentNoteSummary?
    private(set) var note: ComponentNote?
    private(set) var editing: Action?
    private(set) var draft = ""
    private(set) var comparison: String?
    private(set) var waiting: ComponentJSON?
    private(set) var busy = false
    private(set) var uncertain = false
    private(set) var verified = false
    private(set) var message: String?
    private var closed = false
    private var work: Task<Void, Never>?

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         copy: (SelectionHandoff, SelectionExcerpt)? = nil, connected: @escaping () -> Bool) throws {
        guard let source = client.noteSource(for: binding), page.sources.isEmpty, page.editor == nil,
              let workspace = client.catalog?["workspaceID"],
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let generation = item["generation"] else {
            throw ComponentPage.Invalid.unsupported
        }
        self.client = client
        self.binding = binding
        self.source = source
        self.page = page
        self.connected = connected
        self.epoch = client.epoch
        self.workspace = workspace
        self.generation = generation
        handoff = copy?.0
        if let (handoff, excerpt) = copy {
            guard handoff.target.destination == .notes, handoff.client === client, handoff.target.page == binding, handoff.current,
                  Action.create.enabled(client, binding: binding, page: page), AppleNoteText.accepts(excerpt.text)
            else { throw ComponentPage.Invalid.unsupported }
            actions = [.create]
            editing = .create
            draft = excerpt.text
        } else {
            actions = Set(Action.allCases.filter { $0.enabled(client, binding: binding, page: page) })
            guard !actions.isDisjoint(with: [.list, .search, .create]) else {
                throw ComponentPagePresentation.ReviewRequired()
            }
        }
    }

    var current: Bool {
        !closed && connected() && client.epoch == epoch && client.catalog?["workspaceID"] == workspace &&
        client.installations.contains { $0["id"] == binding["installation"] && $0["generation"] == generation } &&
        client.selectionConnector(for: binding) == source && (handoff?.current ?? true)
    }
    var locked: Bool { !current || busy || waiting != nil }
    func permits(_ action: Action) -> Bool { actions.contains(action) && !(uncertain && action.review) }
    func label(_ key: String) -> String { page.localize("@l10n:ui.notes." + key) }

    private func clearList() {
        next = nil
        offset = 0
        listing = nil
        rows = []
    }

    private func clearRecord() {
        selected = nil
        note = nil
        comparison = nil
        draft = ""
        editing = nil
    }

    func close() {
        closed = true
        work?.cancel()
        waiting = nil
        query = ""
        clearList()
        clearRecord()
    }

    func changeQuery(_ text: String) {
        guard !locked, selected == nil, editing == nil, permits(.search), query != text else { return }
        query = text
        clearList()
        verified = false
        if !uncertain { message = nil }
    }

    var canSearch: Bool { !query.trimmed.isEmpty && query.utf8.count <= 256 && !query.utf8.contains(0) }

    func browse(_ action: Action, start: Int = 0) {
        guard !locked, permits(action), selected == nil, editing == nil,
              action == .list || (action == .search && canSearch),
              start == 0 || (listing == action && (start == next || start == max(offset - 10, 0))) else { return }
        clearList()
        if action == .list { query = "" }
        offset = start
        var input = ComponentJSON.object(["offset": .number(Double(start)), "limit": .number(10)])
        if action == .search { input = input.updating("query", .string(query)) }
        invoke(action, input)
    }

    func read(_ row: ComponentNoteSummary) {
        guard !locked, permits(.get), editing == nil,
              selected.map({ $0 == row }) ?? rows.contains(row) else { return }
        note = nil
        selected = row
        invoke(.get, .object(["id": .string(row.id)]))
    }

    func open(_ row: ComponentNoteSummary) {
        guard !locked, permits(.open), editing == nil, comparison == nil,
              selected.map({ $0 == row && note?.summary == row }) ?? rows.contains(row) else { return }
        invoke(.open, row.identity)
    }

    func back() {
        guard !locked, editing == nil, comparison == nil else { return }
        clearRecord()
        if !uncertain { message = nil }
    }

    func edit(_ action: Action) {
        guard !locked, permits(action), editing == nil, comparison == nil, handoff == nil else { return }
        switch action {
        case .create: guard selected == nil else { return }
        case .update, .append: guard let note, note.writable, selected == note.summary else { return }
        default: return
        }
        editing = action
        draft = action == .update ? note?.text ?? "" : ""
        message = nil
        verified = false
    }

    func type(_ value: String) {
        guard !locked, editing != nil, handoff == nil else { return }
        draft = value
    }

    func discard() {
        guard !locked, handoff == nil else { return }
        draft = ""
        comparison = nil
        editing = nil
        if !uncertain { message = nil }
    }

    var dirty: Bool { editing == .update ? draft != note?.text : !draft.isEmpty }

    var change: ComponentJSON? {
        guard let editing, permits(editing) else { return nil }
        if editing == .create {
            guard AppleNoteText.accepts(draft) else { return nil }
            return .object(["text": .string(draft)])
        }
        return note?.input(editing, draft: draft)
    }

    func save() {
        guard !locked, let editing, let change else { return }
        invoke(editing, change)
    }

    private func invoke(_ action: Action, _ input: ComponentJSON) {
        let id = ComponentJSON.string(UUID().uuidString)
        run(action) {
            if let handoff = self.handoff { try await handoff.check() }
            guard self.current else { throw CancellationError() }
            let fields = try self.client.selectionFields(self.handoff?.source, [
                "operation": .string(action.rawValue), "source": .string(action.rawValue),
                "requestID": id, "readOnly": .bool(false), "input": input
            ])
            let result = try await self.client.pageRequest("invoke", binding: self.binding, fields: fields)
            guard self.current else { throw CancellationError() }
            if action.review && result.text("status") == "waiting" {
                guard try action.accepts(result, request: id, source: self.source, input: input)
                else { throw ServerError.invalidResponse }
                self.waiting = result
                return nil
            }
            guard !action.review || result.text("status") != "ok" else { throw ServerError.invalidResponse }
            return result
        }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) {
        guard current, waiting == pending, !busy, let id = pending["approval"],
              let action = pending["review"].flatMap({ Action(rawValue: $0.text("operation")) }) else { return }
        waiting = nil
        run(action) {
            if allow, let handoff = self.handoff { try await handoff.check() }
            guard self.current else { throw CancellationError() }
            return try await self.client.pageRequest("approve", binding: self.binding,
                fields: ["approval": id, "allow": .bool(allow)])
        }
    }

    func pickup(_ pending: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard waiting == pending, let action = pending["review"].flatMap({ Action(rawValue: $0.text("operation")) }),
              let response = await client.pickup(pending, binding: binding, visible: {
                  self.current && self.waiting == pending
              }, interval: interval), current, waiting == pending else { return }
        waiting = nil
        run(action) { response }
    }

    private func run(_ action: Action, request: @escaping @MainActor () async throws -> ComponentJSON?) {
        busy = true
        verified = false
        if !uncertain { message = nil }
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, action.enabled(client, binding: binding, page: page) else { close(); return }
                guard let reply = try await request() else { return }
                guard current, !Task.isCancelled else { close(); return }
                guard reply.text("status") == "ok", let data = reply["data"] else {
                    fail(reply, action)
                    return
                }
                try receive(data, action)
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if case ServerError.response(let code, _) = error, [401, 403, 404].contains(code) {
                    close()
                    await client.refresh(force: true)
                } else if case ServerError.response(409, _) = error {
                    fail(.object(["appleFailure": .string("conflict")]), action)
                } else {
                    fail(.object(["status": .string(action.review ? "unknown" : "failed")]), action)
                }
            }
        }
    }

    private func fail(_ reply: ComponentJSON, _ action: Action) {
        let failure = reply.text("appleFailure")
        uncertain = uncertain || (action.review && (["unknown", "partial"].contains(failure) ||
            !["denied", "failed", "cancelled"].contains(reply.text("status")) && failure != "conflict"))
        // Keep a draft for manual comparison only. The new revision must
        // never become authority to replay an old update or append.
        if failure == "conflict", action == .update || action == .append {
            comparison = draft
            draft = ""
            note = nil
            editing = nil
            clearList()
        } else {
            query = ""
            clearList()
            clearRecord()
        }
        message = uncertain ? label("unknown") : failure == "conflict" ? label("conflict") :
            reply.pickupNotice ?? label("error")
    }

    private func receive(_ data: ComponentJSON, _ action: Action) throws {
        if action.review {
            guard data == .object(["status": .string("verified"), "readBack": .bool(true)]) else {
                throw ServerError.invalidResponse
            }
            verified = true
            if action != .open { clearList(); clearRecord(); query = "" }
        } else if action == .get {
            guard let selected else { throw ServerError.invalidResponse }
            let detail = try ComponentNote(data, selected: selected)
            note = detail
            self.selected = detail.summary
            if let index = rows.firstIndex(of: selected) { rows[index] = detail.summary }
        } else {
            guard let items = data["items"]?.arrayValue, items.count <= 10,
                  Set(items.map(\.fieldID)).count == items.count else { throw ServerError.invalidResponse }
            if let more = data["next"] {
                guard let n = more.intValue, n == offset + 10, n <= 1_000_000 else { throw ServerError.invalidResponse }
                next = n
            }
            rows = try items.map { try ComponentNoteSummary($0) }
            listing = action
        }
    }
}

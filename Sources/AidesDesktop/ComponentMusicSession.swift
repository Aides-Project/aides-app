import AidesCore
import Foundation
import Observation

/// Private, bounded metadata for one visible page. There is no background
/// library read. The only poll collects a decision on an explicit request.
@MainActor @Observable
final class ComponentMusicSession {
    typealias Action = ComponentMusicAction
    typealias Item = ComponentMusicItem

    let client: ComponentClient
    let binding: ComponentJSON
    let source: ComponentJSON
    let page: ComponentPage
    private let epoch: UUID
    private let workspace: ComponentJSON
    private let generation: ComponentJSON
    private let connected: () -> Bool
    private let actions: Set<Action>
    private(set) var kind = LibraryMusicKind.song
    private(set) var query = ""
    private(set) var name = ""
    private(set) var result: ComponentMusicPage?
    private var parents: [ComponentMusicPage] = []
    private(set) var song: Item?
    private(set) var playlist: Item?
    private var revision = ""
    private(set) var saved: Item?
    private(set) var waiting: ComponentJSON?
    // All six explicit actions are outbound. Keep only the in-flight
    // selection and page cursor until local approval or remote pickup.
    private struct Read {
        let selection: Item?
        let offsets: [Int]
    }
    private var pendingRead: Read?
    private var preview: ComponentJSON?
    private(set) var message: String?
    private(set) var opened = false
    private(set) var uncertain = false
    private(set) var busy = false
    private var revoked = false
    private var closed = false
    private var work: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    init(client: ComponentClient, binding: ComponentJSON, page: ComponentPage,
         connected: @escaping () -> Bool) throws {
        guard let source = client.musicSource(for: binding), page.sources.isEmpty, page.editor == nil,
              let workspace = client.catalog?["workspaceID"],
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let generation = item["generation"] else { throw ComponentPage.Invalid.unsupported }
        self.client = client
        self.binding = binding
        self.page = page
        self.source = source
        self.connected = connected
        self.epoch = client.epoch
        self.generation = generation
        self.workspace = workspace
        actions = Set(Action.allCases.filter { $0.enabled(client, binding: binding, page: page) })
        guard current, !actions.isDisjoint(with: [.list, .search, .createplaylist]) else {
            throw ComponentPagePresentation.ReviewRequired()
        }
    }

    var current: Bool {
        !closed && connected() && client.epoch == epoch && client.catalog?["workspaceID"] == workspace &&
        client.installations.contains { $0["id"] == binding["installation"] && $0["generation"] == generation } &&
        client.selectionConnector(for: binding) == source
    }
    var locked: Bool { revoked || !current || busy || waiting != nil }
    func permits(_ action: Action) -> Bool { !revoked && actions.contains(action) && !(uncertain && action.mutation) }
    func label(_ key: String) -> String { page.localize("@l10n:ui.music." + key) }
    var canSearch: Bool { Item.valid(query, max: 128) }
    var canCreate: Bool { Item.valid(name, max: 128) && name.trimmed == name }
    var canChoose: Bool { permits(.append) && permits(.get) }
    var canGoBack: Bool { !parents.isEmpty }

    private func forget() {
        expiry?.cancel()
        expiry = nil
        deadline = nil
        result = nil
        parents = []
        saved = nil
        opened = false
        song = nil
        playlist = nil
        revision = ""
        query = ""
        name = ""
        waiting = nil
        pendingRead = nil
        preview = nil
    }

    func close() {
        closed = true
        work?.cancel()
        forget()
        message = nil
    }

    // The device's handles last at most ten minutes. Start one conservative
    // deadline at the first request regardless of subsequent reads or writes.
    private func startExpiry() {
        guard deadline == nil else { return }
        let end = ContinuousClock.now.advanced(by: .seconds(590))
        deadline = end
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            self?.expire()
        }
    }

    func expire(now: ContinuousClock.Instant = .now) {
        guard let deadline, deadline <= now else { return }
        if preview != nil && (busy || waiting != nil) { uncertain = true }
        work?.cancel()
        forget()
        message = label(uncertain ? "unknown" : "expired")
    }

    private func clearResults() {
        parents = []
        saved = nil
        result = nil
        opened = false
        if !uncertain { message = nil }
    }

    func category(_ value: LibraryMusicKind) {
        guard !locked, value != kind, value != .video else { return }
        clearResults()
        kind = value
    }

    func changeQuery(_ text: String) {
        guard !locked, permits(.search), query != text else { return }
        clearResults()
        query = text
    }

    func changeName(_ text: String) {
        guard !locked, permits(.createplaylist) else { return }
        name = text
    }

    func browse(_ action: Action) {
        guard !locked, permits(action), action == .list || (action == .search && canSearch) else { return }
        clearResults()
        if action == .list { query = "" }
        read(action, selection: nil, offsets: [])
    }

    func details(_ row: Item) {
        guard !locked, permits(.get), displayed(row) else { return }
        if let result, row != result.item { parents.append(result) }
        if playlist?.id == row.id { playlist = nil; revision = "" }
        if song?.id == row.id { song = nil }
        saved = nil
        read(.get, selection: row, offsets: [])
    }

    func back() {
        guard !locked, let previous = parents.popLast() else { return }
        result = previous
        opened = false
    }

    func move(forward: Bool) {
        guard !locked, let result else { return }
        var offsets = result.offsets
        if forward {
            guard let n = result.next else { return }
            offsets.append(n)
        } else {
            guard offsets.popLast() != nil else { return }
        }
        read(result.action, selection: result.item, offsets: offsets)
    }

    private func read(_ action: Action, selection: Item?, offsets: [Int]) {
        var fields: [String: ComponentJSON] = ["offset": .number(Double(offsets.last ?? 0))]
        if let selection { fields["id"] = .string(selection.id) }
        else { fields["kind"] = .string(kind.rawValue) }
        if action == .search { fields["query"] = .string(query) }
        invoke(action, input: .object(fields), read: Read(selection: selection, offsets: offsets))
    }

    private func displayed(_ row: Item) -> Bool {
        row == saved || row == result?.item || result?.rows.contains(row) == true
    }

    func choose(_ row: Item) {
        guard !locked, canChoose, displayed(row) else { return }
        if row.kind == .song { song = row }
        if let result, row == result.item, result.writable {
            playlist = row
            revision = result.revision
        }
    }

    func clearSelection() {
        guard !locked else { return }
        song = nil
        playlist = nil
        revision = ""
    }

    func locate(_ row: Item) {
        guard !locked, row.kind != .video, displayed(row) else { return }
        invoke(.open, input: row.identity)
    }

    func create() {
        guard !locked, canCreate else { return }
        invoke(.createplaylist, input: .object(["name": .string(name)]))
    }

    func append() {
        guard !locked, canChoose, let song, let playlist, playlist.id != song.id, !revision.isEmpty else { return }
        let input = playlist.identity.updating("revision", .string(revision))
            .updating("isPublic", .bool(playlist.isPublic)).updating("songID", .string(song.id))
            .updating("songName", .string(song.name)).updating("artist", .string(song.artist))
        invoke(.append, input: input)
    }

    private func invoke(_ action: Action, input: ComponentJSON, read: Read? = nil) {
        if let deadline, deadline <= .now { expire(); return }
        guard permits(action), let definition = page.action(action.rawValue),
              (try? ComponentPage.parameters(definition, state: input, row: .null)) == input else { return }
        startExpiry()
        let id = ComponentJSON.string(UUID().uuidString)
        pendingRead = read
        if action.mutation { preview = input }
        run(action) {
            let response = try await self.client.pageRequest("invoke", binding: self.binding, fields: [
                "operation": .string(action.rawValue), "source": .string(action.rawValue),
                "requestID": id, "readOnly": .bool(false), "input": input
            ])
            guard self.current, !Task.isCancelled else { throw CancellationError() }
            if response.text("status") == "waiting" {
                guard try ComponentAppleReview.accepts(response, request: id,
                    source: self.source, input: input, profile: "apple.music", operation: action.rawValue)
                else { throw ServerError.invalidResponse }
                self.waiting = response
                return nil
            }
            guard response.text("status") != "ok" else { throw ServerError.invalidResponse }
            return response
        }
    }

    func decide(_ pending: ComponentJSON, allow: Bool) {
        if let deadline, deadline <= .now { expire(); return }
        guard current, !busy, waiting == pending, let id = pending["approval"],
              let action = pending["review"].flatMap({ Action(rawValue: $0.text("operation")) }) else { return }
        waiting = nil
        run(action) {
            let result = try await self.client.pageRequest("approve", binding: self.binding,
                fields: ["approval": id, "allow": .bool(allow)])
            guard allow || result.text("status") != "ok" else { throw ServerError.invalidResponse }
            return result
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

    private func run(_ action: Action,
                     request: @escaping @MainActor () async throws -> ComponentJSON?) {
        busy = true
        opened = false
        if !uncertain { message = nil }
        work = Task {
            defer { busy = false; work = nil }
            do {
                guard current, action.enabled(client, binding: binding, page: page) else { close(); return }
                try Task.checkCancellation()
                guard let reply = try await request() else { return }
                try Task.checkCancellation()
                guard current else { close(); return }
                guard reply.text("status") == "ok", let data = reply["data"] else { fail(reply, action); return }
                try complete(data, action)
            } catch {
                guard !Task.isCancelled else { return }
                guard current else { close(); return }
                if case ServerError.response(let code, _) = error, [401, 403, 404].contains(code) {
                    close()
                    await client.refresh(force: true)
                } else if case ServerError.response(409, _) = error {
                    fail(.object(["appleFailure": .string("conflict")]), action)
                } else {
                    fail(.object(["status": .string(action.mutation ? "unknown" : "failed")]), action)
                }
            }
        }
    }

    private func complete(_ data: ComponentJSON, _ action: Action) throws {
        if !action.mutation {
            guard let pendingRead else { throw ServerError.invalidResponse }
            self.pendingRead = nil
            let value = try ComponentMusicPage(data, action: action, kind: kind,
                                               selection: pendingRead.selection, offsets: pendingRead.offsets)
            if let item = value.item, playlist?.id == item.id,
               value.revision != revision || playlist != item {
                playlist = nil
                revision = ""
                message = label("conflict")
            }
            result = value
            return
        }
        guard let preview else { throw ServerError.invalidResponse }
        self.preview = nil
        if action == .open {
            guard data == .object(["opened": .bool(true)]) else { throw ServerError.invalidResponse }
            opened = true
            return
        }
        guard data.objectValue?.count == 2, data.flag("verified"), let raw = data["item"]
        else { throw ServerError.invalidResponse }
        let fresh = try Item(raw)
        guard fresh.verified(for: action, input: preview) else { throw ServerError.invalidResponse }
        clearResults()
        clearSelectionAfterWrite(action)
        saved = fresh
    }

    private func clearSelectionAfterWrite(_ action: Action) {
        playlist = nil
        revision = ""
        if action == .append { song = nil }
        else { name = "" }
    }

    private func fail(_ reply: ComponentJSON, _ action: Action) {
        let reason = reply.text("appleFailure")
        // Keep the recovery notice visible but retire this session's controls.
        // A denial of a single approval does not revoke the underlying grant.
        revoked = ["revoked", "unauthorized"].contains(reason)
        uncertain = uncertain || (action.mutation && (["unknown", "partial", "timeout"].contains(reason) ||
            !["denied", "failed", "cancelled"].contains(reply.text("status")) && reason != "conflict"))
        forget()
        if uncertain { message = label("unknown") }
        else if reason == "conflict" { message = label("conflict") }
        else if revoked { message = label("denied") }
        else if ["unsupported", "unavailable", "offline"].contains(reason) { message = label("unavailable") }
        else { message = reply.pickupNotice ?? label("unavailable") }
    }
}

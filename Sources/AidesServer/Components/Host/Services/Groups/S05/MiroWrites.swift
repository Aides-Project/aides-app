import AidesCore
import Foundation

extension MiroAPI {
    /// No server-side compare-and-swap is available. Refuse stale previews,
    /// then revalidate the relevant frame, policy and item before each PATCH.
    func runWrite() async throws -> CJ {
        guard ["move","edit","create"].contains(scope.operation) else { throw ComponentAdapterError.denied }
        let board = try await metadata()
        let page = try await page("items")
        let snapshot = try MiroSnapshot(scope, board: board, page: page, connectors: MiroPage())
        guard !snapshot.partial, scope.input["boardVersion"] == .string(snapshot.version)
        else { throw ComponentAdapterError.conflict }
        switch scope.operation {
        case "create": return try await create(snapshot)
        case "edit": return try await edit(snapshot)
        default: return try await layout(snapshot)
        }
    }

    private func validateBoard(_ snapshot: MiroSnapshot) async throws {
        guard try await metadata().revision == snapshot.board.revision else { throw ComponentAdapterError.conflict }
    }

    private func get(_ id: String, parent: MiroItem?) async throws -> MiroItem {
        let raw = try await send(.get(scope.path + ["items",id], []))
        guard raw["id"] == .string(id) else { throw ComponentAdapterError.denied }
        return try MiroItem(raw, scope: scope, parent: parent)
    }

    private func checkedFrame(_ frame: String, _ snapshot: MiroSnapshot) async throws -> MiroItem? {
        if frame == "canvas" { return nil }
        guard let expected = snapshot.items[frame], expected.kind == "frame", !expected.locked
        else { throw ComponentAdapterError.conflict }
        let fresh = try await get(frame, parent: nil)
        guard fresh.version == expected.version else { throw ComponentAdapterError.conflict }
        return fresh
    }

    private func current(_ id: String, _ snapshot: MiroSnapshot) async throws -> MiroItem {
        guard let expected = snapshot.items[id], expected.row["editable"] == .bool(true)
        else { throw ComponentAdapterError.conflict }
        try await validateBoard(snapshot)
        let parent = try await checkedFrame(expected.frame, snapshot)
        let item = try await get(id, parent: parent)
        guard item.version == expected.version else { throw ComponentAdapterError.conflict }
        return item
    }

    private func readback(_ id: String, frame: String, snapshot: MiroSnapshot) async throws -> MiroItem {
        let parent = try await checkedFrame(frame, snapshot)
        let item = try await get(id, parent: parent)
        try await validateBoard(snapshot)
        return item
    }

    private func create(_ snapshot: MiroSnapshot) async throws -> CJ {
        let input = scope.input
        guard let kind = input["kind"]?.stringValue, let shape = input["shape"],
              let text = input["text"]?.stringValue else { throw ComponentAdapterError.invalid }
        let frame = try MiroScope.frame(input["frame"])
        let point = try MiroPoint(input)
        let parent = try await checkedFrame(frame, snapshot)
        let local = try parent?.localTarget(point, width: 200, height: 200) ?? point
        let sticky = kind == "sticky_note"
        var fields: [String:CJ] = [
            "data":.object(["content":.string(MiroText.escaped(text)), "shape":shape]),
            "position":.object(["x":.number(local.x), "y":.number(local.y), "origin":.string("center"),
                                "relativeTo":.string(parent == nil ? "canvas_center" : "parent_top_left")]),
            "geometry":.object(sticky ? ["width":.int(200)] : ["width":.int(200),"height":.int(200)])
        ]
        if let parent { fields["parent"] = .object(["id":.string(parent.id)]) }
        try await validateBoard(snapshot)
        let response = try await send(.create(scope.path + [sticky ? "sticky_notes" : "shapes"], .object(fields)))
        let id = try MiroScope.id(response["id"])
        guard snapshot.items[id] == nil else { throw ComponentAdapterError.unknown }
        let fresh = try await readback(id, frame: frame, snapshot: snapshot)
        guard fresh.kind == kind, fresh.raw["data"]?["shape"] == shape,
              fresh.row["title"] == .string(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              fresh.center == point, fresh.width == 200, fresh.height == 200
        else { throw ComponentAdapterError.unknown }
        return result("ok", rows: [fresh.row], fields: ["completed":.int(1)])
    }

    private func edit(_ snapshot: MiroSnapshot) async throws -> CJ {
        let id = try MiroScope.id(scope.input["id"])
        let old = try await current(id, snapshot)
        guard scope.input["version"] == .string(old.version), let text = scope.input["text"]?.stringValue
        else { throw ComponentAdapterError.conflict }
        let body = CJ.object(["data":.object(["content":.string(MiroText.escaped(text))])])
        let path = scope.path + [old.kind == "shape" ? "shapes" : "sticky_notes",id]
        let response = try await send(.edit(path, body))
        guard response["id"] == .string(id) else { throw ComponentAdapterError.unknown }
        let fresh = try await readback(id, frame: old.frame, snapshot: snapshot)
        guard fresh.row["title"] == .string(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              fresh.kind == old.kind, fresh.center == old.center, fresh.version != old.version,
              fresh.raw["style"] == old.raw["style"], fresh.raw["geometry"] == old.raw["geometry"],
              fresh.raw["data"]?["shape"] == old.raw["data"]?["shape"]
        else { throw ComponentAdapterError.unknown }
        return result("ok", rows: [fresh.row], fields: ["completed":.int(1)])
    }

    private func layout(_ snapshot: MiroSnapshot) async throws -> CJ {
        // Reject the whole preview before writing anything if *any* move
        // was invalid, unselected, locked or no longer fits its original frame.
        let patches = try scope.moves.enumerated().map { index, move -> MiroPatch in
            guard let item = snapshot.items[move.id] else { throw ComponentAdapterError.conflict }
            if move.frame != "canvas" {
                guard let frame = snapshot.items[move.frame] else { throw ComponentAdapterError.conflict }
                _ = try frame.localTarget(move.to, width: item.width, height: item.height)
            }
            return try MiroPatch(scope, index: index, current: item.row)
        }
        var completed = 0
        var receipts = patches.map { patch in
            ["id":.string(patch.move.id), "kind":.string(snapshot.items[patch.move.id]?.kind ?? ""),
             "link":.string(scope.link(patch.move.id)), "state":.string("skipped")] as [String:CJ]
        }
        var fields = [String:CJ]()
        for (index, patch) in patches.enumerated() {
            var started = false
            do {
                let old = try await current(patch.move.id, snapshot)
                guard try MiroPatch(scope, index: index, current: old.row) == patch else {
                    throw ComponentAdapterError.conflict
                }
                started = true
                let response = try await send(.move(patch))
                guard response["id"] == .string(old.id) else { throw ComponentAdapterError.unknown }
                let fresh = try await readback(old.id, frame: old.frame, snapshot: snapshot)
                guard fresh.kind == old.kind, fresh.center == patch.move.to, fresh.frame == old.frame,
                      fresh.raw["data"] == old.raw["data"], fresh.raw["style"] == old.raw["style"],
                      fresh.raw["geometry"] == old.raw["geometry"] else { throw ComponentAdapterError.unknown }
                try confirm(patch, fresh.row)
                receipts[index]["state"] = .string("moved")
                completed += 1
            } catch ComponentAdapterError.denied {
                throw ComponentAdapterError.denied
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                var state = started ? "unknown" : "failed"
                if let delay = error as? MiroThrottle { fields["retryAfter"] = .int(delay.seconds) }
                if let status = error as? MiroRejected {
                    state = [409,412].contains(status.code) ? "conflict" : "failed"
                }
                if !started && error as? ComponentAdapterError == .conflict { state = "conflict" }
                receipts[index]["state"] = .string(state)
                break
            }
        }
        fields["completed"] = .int(completed)
        return result(completed == patches.count ? "ok" : "partial", rows: receipts.map(CJ.object), fields: fields)
    }
}

struct MiroRejected: Error { let code: Int }
struct MiroThrottle: Error { let seconds: Int }

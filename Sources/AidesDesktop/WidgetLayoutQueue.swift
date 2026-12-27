import Accessibility
import AidesCore
import Foundation
import Observation

/// One serial editor per Area client, shared by the gallery, Dashboard and
/// keyboard commands. Closing a sheet never cancels a user's queued placements.
@MainActor @Observable
final class WidgetLayoutQueue {
    private enum Edit {
        case place(WidgetGridSize), resize(WidgetGridSize), hide, rename(String)
        case move(WidgetGridPosition), restore(WidgetGrid)

        func apply(_ id: String, to input: WidgetLayoutProjection) throws -> WidgetLayoutProjection {
            var next = input
            switch self {
            case .place(let size): next.grid = try input.grid.placing(id, size: size)
            case .resize(let size): next.grid = try input.grid.resizing(id, to: size)
            case .hide: next.grid = try input.grid.hiding(id)
            case .rename(let name): next.names[id] = name
            case .move(let target): next.grid = try input.grid.moving(id, to: target)
            case .restore(let before): next.grid = before
            }
            return next
        }
    }

    private struct Request {
        let id: String
        let requestID = UUID()
        let columns: Int
        let edit: Edit
    }

    private weak var client: ComponentClient?
    private var snapshot: WidgetLayoutSnapshot?
    private var projection: WidgetLayoutProjection?
    private var viewport: Int?
    private var undoMove: (id: String, before: WidgetGrid)?
    private var queue = [Request]()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var proposal: WidgetLayoutProjection?
    private(set) var pending = Set<String>()
    private(set) var token = UUID()
    private var editMessage: String?

    /// A present, unreadable v2 response is not evidence of an old host.
    /// Resolve copy when displaying it, including after a language change.
    enum ReadOnlyReason: Equatable {
        case legacyHost, unverified

        var message: String {
            switch self {
            case .legacyHost:
                ccText("Update Aides on the workspace host to edit widgets.",
                       "请更新工作区主机上的 Aides 后再编辑小组件。")
            case .unverified:
                ccText("Couldn’t verify the widget layout. Reload to check it before editing.",
                       "未能核实小组件布局，请重新载入并核对后再编辑。")
            }
        }
    }

    var readOnlyReason: ReadOnlyReason? {
        guard !editable, let catalog = client?.catalog else { return nil }
        guard let layout = catalog["widgetGrid"], layout["version"]?.intValue != 1 else { return .legacyHost }
        return .unverified
    }

    var message: String? { readOnlyReason?.message ?? editMessage }

    init(client: ComponentClient) {
        self.client = client
        catalogChanged()
    }

    var editable: Bool { snapshot != nil && grid != nil }
    var canEdit: Bool { editable && (busy || client?.busy == false) }
    var grid: WidgetGrid? { projection?.grid }
    var busy: Bool { !queue.isEmpty }
    var canUndo: Bool { canEdit && !busy && undoMove?.before.columns == columns }
    func name(_ id: String) -> String { projection?.names[id] ?? "" }
    func isPlaceholder(_ id: String) -> Bool { snapshot?.scope.members[id]?.placeholder == true }

    func isPlacing(_ id: String) -> Bool {
        guard pending.contains(id) else { return false }
        return queue.contains { request in
            if case .place = request.edit { return request.id == id }
            return false
        }
    }

    func matches(_ binding: ComponentJSON, installation: ComponentJSON) -> Bool {
        guard let snapshot else { return client?.catalog != nil && client?.catalog?["widgetGrid"] == nil }
        guard let member = snapshot.scope.members[binding.fieldID] else { return false }
        return binding["version"]?.intValue == member.version &&
            installation["generation"]?.stringValue == member.generation &&
            binding["installation"] == installation["id"] &&
            binding["area"]?.stringValue == snapshot.scope.area.uuidString && binding.items("projects").isEmpty
    }

    private var columns: Int { viewport ?? snapshot?.columns ?? WidgetGrid.columnRange.lowerBound }

    func setColumns(_ count: Int) {
        guard WidgetGrid.columnRange.contains(count), viewport != count else { return }
        let previous = columns
        viewport = count
        guard previous != count else { return }
        token = UUID()
        reproject()
    }

    /// The client's catalog is replaced synchronously on revocation, expiry or
    /// lease change. Drop both speculative positions and aliases at that point.
    func catalogChanged() {
        guard let client else { return }
        let latest = WidgetLayoutSnapshot(client)
        if let latest, let snapshot {
            if latest.sameLayout(as: snapshot) {
                self.snapshot = latest
                return
            }
            // change() refreshes before it returns the receipt. The matching
            // observed layout alone cannot confirm that this was our edit.
            if let proposal, latest.scope == snapshot.scope, latest.areaRevision > snapshot.areaRevision,
               latest.matches(proposal) { return }
        }
        let interrupted = busy
        worker?.cancel()
        worker = nil
        queue.removeAll()
        pending.removeAll()
        proposal = nil
        undoMove = nil
        token = UUID()
        snapshot = latest
        editMessage = interrupted && latest != nil ? Self.conflict : nil
        reproject()
    }

    private static var conflict: String {
        ccText("The dashboard changed. Check the current layout before editing again.",
               "仪表板已变化，请核对当前布局后再编辑。")
    }

    /// Keep the original width of each deliberate edit. Window resizes only
    /// project the final result, never turn a temporary reflow into a write.
    private func reproject() {
        guard let snapshot else {
            projection = client.flatMap { WidgetLayoutProjection(legacy: $0, columns: columns) }
            return
        }
        do {
            var result = try WidgetLayoutProjection(snapshot, columns: queue.first?.columns ?? columns)
            for request in queue {
                result.grid = try result.grid.projected(to: request.columns)
                result = try request.edit.apply(request.id, to: result)
            }
            result.grid = try result.grid.projected(to: columns)
            projection = result
        } catch {
            projection = nil
            editMessage = Self.conflict
        }
    }

    @discardableResult func place(_ id: String, size: WidgetGridSize) -> Bool {
        guard grid?[id]?.hidden == true, !isPlaceholder(id) else { return false }
        return submit(id, .place(size))
    }

    @discardableResult func resize(_ id: String, to size: WidgetGridSize) -> Bool {
        guard grid?[id]?.hidden == false else { return false }
        return submit(id, .resize(size))
    }

    @discardableResult func hide(_ id: String) -> Bool {
        guard grid?[id]?.hidden == false else { return false }
        return submit(id, .hide)
    }

    @discardableResult func rename(_ id: String, to name: String) -> Bool {
        guard WidgetLayoutSnapshot.validName(name) else {
            editMessage = ccText("Use up to 80 characters without line breaks.", "请输入不超过 80 个字符的单行名称。")
            return false
        }
        return submit(id, .rename(name.trimmed))
    }

    @discardableResult func move(_ id: String, to target: WidgetGridPosition, token: UUID) -> Bool {
        guard !busy, token == self.token else { return false }
        return submit(id, .move(target))
    }

    @discardableResult func undo() -> Bool {
        guard canUndo, let undoMove else { return false }
        return submit(undoMove.id, .restore(undoMove.before))
    }

    @discardableResult private func submit(_ id: String, _ edit: Edit) -> Bool {
        guard canEdit, let projection, projection.grid[id] != nil, !pending.contains(id) else { return false }
        do {
            let result = try edit.apply(id, to: projection)
            guard result != projection else { return false }
            if !busy { editMessage = nil }
            queue.append(Request(id: id, columns: columns, edit: edit))
            pending.insert(id)
            self.projection = result
            token = UUID()
            if worker == nil {
                worker = Task { [weak self] in await self?.drain() }
            }
            return true
        } catch {
            editMessage = ccText("This widget won’t fit there. Try a different position.",
                                 "这个位置放不下该小组件，请换个位置。")
            return false
        }
    }

    private func drain() async {
        while let request = queue.first, let base = snapshot, let client, !Task.isCancelled {
            do {
                let before = try WidgetLayoutProjection(base, columns: request.columns)
                let result = try request.edit.apply(request.id, to: before)
                proposal = result
                let fields = try base.payload(result, requestID: request.requestID)
                let receipt = try await client.change("widgetLayout", fields, at: base.scope.revision)
                guard queue.first?.requestID == request.requestID else { return }
                guard let latest = WidgetLayoutSnapshot(client),
                      latest.validates(receipt, for: request.requestID, after: base),
                      latest.matches(result) else {
                    abandonUnconfirmed()
                    return
                }
                snapshot = latest
                undoMove = nil
                if case .move = request.edit { undoMove = (request.id, before.grid) }
                announce(request, in: result.grid)
            } catch {
                guard queue.first?.requestID == request.requestID else { return }
                if error is CancellationError || Task.isCancelled {
                    // The transport reports a replaced or disconnected lease
                    // this way. No follow-up request may cross to its successor.
                    client.invalidate()
                    return
                }
                // A lost reply was already queried on the original lease by
                // change(). Never replay it or silently overwrite another edit.
                guard let current = WidgetLayoutSnapshot(client), current.sameLayout(as: base) else {
                    abandonUnconfirmed()
                    return
                }
                snapshot = current
                editMessage = ccText("Couldn’t confirm a widget change. Check the dashboard before trying again.",
                                     "未能确认小组件更改，请检查仪表板后再试。")
            }
            proposal = nil
            pending.remove(request.id)
            queue.removeFirst()
            token = UUID()
            reproject()
        }
        worker = nil
    }

    private func announce(_ request: Request, in grid: WidgetGrid) {
        var text = switch request.edit {
        case .place: ccText("Widget added.", "已添加小组件。")
        case .resize: ccText("Widget resized.", "已调整小组件大小。")
        case .hide: ccText("Widget removed from the dashboard.", "已从仪表板移除小组件。")
        case .rename: ccText("Display name saved.", "已保存显示名称。")
        case .move: ccText("Widget moved.", "已移动小组件。")
        case .restore: ccText("Move undone.", "已撤销移动。")
        }
        if let item = grid[request.id], !item.hidden, let p = item.position {
            text += " " + WidgetGalleryCard.specification(item.size)
            text += ccText(", row \(p.row + 1), column \(p.column + 1).", "，第 \(p.row + 1) 行，第 \(p.column + 1) 列。")
        }
        AccessibilityNotification.Announcement(text).post()
    }

    private func abandonUnconfirmed() {
        proposal = nil
        queue.removeAll()
        pending.removeAll()
        worker = nil
        undoMove = nil
        token = UUID()
        catalogChanged()
        reproject()
        editMessage = ccText("Couldn’t confirm the saved layout. Review the dashboard before making more changes.",
                             "未能核实保存结果，请核对仪表板后再继续更改。")
    }
}

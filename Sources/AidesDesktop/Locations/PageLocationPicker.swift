import AidesCore
import Foundation
import Observation

/// A location is offered only to the View which owns its listing. A second
/// page, a service root or another Mac with the same name is never a fallback.
struct PageLocationGrant: Equatable {
    let scope: LocationScope
    let page, binding, host, epoch: UUID
    let source: String
    let listing: ComponentJSON

    func root(_ reply: FileLocationReply) throws -> FileLocation {
        let candidates = try scope.authorized(reply).filter {
            $0.provider == .host && $0.device == host && $0.id.binding == binding && $0.id.page == page
        }
        guard candidates.count == 1, let location = candidates.first else { throw ServerError.invalidResponse }
        return location
    }

    func accepts(_ location: FileLocation) -> Bool {
        location.status == .available && location.actions.isSuperset(of:[.browse,.select]) &&
            location.id.workspace == scope.workspace && location.id.area == scope.area &&
            location.id.project == scope.project && location.provider == .host && location.device == host &&
            location.id.binding == binding && location.id.page == page
    }

    func selection(_ item: FileLocationItem, in directory: LocationDirectory) throws -> FileLocationRequest {
        guard accepts(directory.location), directory.items.contains(item), item.kind == "file",
              item.actions.contains(.select), !item.version.isEmpty, let size = item.size, size >= 0,
              directory.path.isEmpty else { throw ServerError.invalidResponse }
        return .init(workspace:scope.workspace, area:scope.area, project:scope.project,
                     reference:directory.location.id, action:.select, item:item.id, destination:page.uuidString)
    }
}

extension ComponentClient {
    /// Never opt in just because a script calls one of its fields "handle".
    func locationGrant(_ source: ComponentJSON, view: ComponentJSON, listing: ComponentJSON,
                       workspace: UUID, host: UUID) -> PageLocationGrant? {
        guard let area, areaEnabled, catalog?["fileLocationPicker"]?.intValue == 1,
              catalog?["workspaceID"] == .string(workspace.uuidString),
              let page = UUID(uuidString:view.fieldID), let id = UUID(uuidString:view.text("connector")),
              let connector = bindings.first(where:{ $0.fieldID == id.uuidString }),
              let grant = connector["fileSelections"]?["source"], grant.strings("actions").contains("read"),
              let resource = grant["resource"]?.stringValue, connector.strings("resources").contains(resource),
              let package = installations.first(where:{ $0["id"] == view["installation"] }),
              package.canJoinArea, isMember(package), !source.fieldID.isEmpty,
              let op = nativeHostOperation(source,page:view), op.strings("availability").contains("view"),
              op.strings("effects") == ["read"], op["execution"]?["capability"] == .string("file"),
              op["execution"]?["action"] == .string("list"), op["execution"]?["profile"] == nil,
              let rows = listing["items"]?.arrayValue, rows.allSatisfy({ $0["kind"] == .string("external") })
        else { return nil }
        if let explicit = source["input"]?["resource"] {
            guard explicit == .string(resource) else { return nil }
        } else {
            let ordinary = connector.strings("resources").filter { connector["apple"] == nil || $0 != "apple" }
            guard ordinary == [resource] else { return nil }
        }
        return PageLocationGrant(scope:.init(workspace:workspace,area:area,project:project),
                                 page:page,binding:id,host:host,epoch:epoch,source:source.fieldID,listing:listing)
    }
}

/// Only the validated selection is projected into the original data source.
/// The directory handle, if present for a separate save operation, is unchanged.
struct PageLocationPicks {
    struct Pick {
        let grant: PageLocationGrant
        let row: ComponentJSON
    }
    private var picks = [String:[String:Pick]]()

    var isEmpty: Bool { picks.values.allSatisfy(\.isEmpty) }

    func hasRow(source: String) -> Bool { picks[source]?[""] != nil }

    mutating func set(_ pick: Pick?, source: String, field: String) {
        guard pick == nil || pick?.grant.source == source else { return }
        picks[source,default:[:]][field] = pick
    }

    func project(_ original: [String:ComponentJSON], epoch: UUID) -> [String:ComponentJSON] {
        var result = original
        for (id, fields) in picks {
            guard let listing = original[id] else { continue }
            let rows = fields.values.compactMap {
                $0.grant.epoch == epoch && $0.grant.listing == listing ? $0.row : nil
            }
            if !rows.isEmpty { result[id] = listing.updating("items",.array(rows)) }
        }
        return result
    }

    func row(_ grant: PageLocationGrant, field: String) -> ComponentJSON? {
        guard let pick = picks[grant.source]?[field], pick.grant == grant else { return nil }
        return pick.row
    }
}

@MainActor @Observable
final class PageLocationPicker {
    typealias Send = @MainActor (FileLocationRequest) async throws -> FileLocationReply
    let grant: PageLocationGrant
    private let send: Send
    private let valid: @MainActor () -> Bool
    private var sequence = UUID()
    private(set) var busy = false
    private(set) var directory: LocationDirectory?
    private(set) var notice: String?
    private(set) var deadline: ContinuousClock.Instant?
    var search = ""
    var sort: LocationSort = .name
    var current: Bool { valid() }
    var visible: [FileLocationItem] {
        guard let directory, current else { return [] }
        return sort.order(directory.items.filter {
            $0.kind == "file" && $0.actions.contains(.select) &&
            (search.isEmpty || $0.name.localizedStandardContains(search))
        })
    }

    init(_ grant: PageLocationGrant, valid: @escaping @MainActor () -> Bool, send: @escaping Send) {
        self.grant = grant
        self.send = send
        self.valid = valid
    }

    func clear(_ reason: FileLocationStatus? = nil) {
        sequence = UUID()
        busy = false
        directory = nil
        deadline = nil
        search = ""
        notice = reason?.locationNotice
    }

    private func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard current, sequence == token, deadline.map({ .now < $0 }) ?? true else { throw CancellationError() }
    }

    /// A catalogue refresh invalidates the View independently. While this
    /// sheet is open, also drop metadata if the host retires its reference.
    func revalidate() async {
        guard !busy, let directory else { return }
        let token = sequence
        do {
            try check(token)
            let reply = try await send(grant.scope.list())
            try check(token)
            let root = try grant.root(reply)
            if root != directory.location { clear(root.status == .available ? .expired : root.status) }
        } catch {
            if sequence == token && !Task.isCancelled { clear(.unavailable) }
        }
    }

    func load(more: Bool = false) async {
        guard !busy, !more || directory?.next != nil else { return }
        if !more { clear() }
        let token = sequence
        busy = true
        defer { if sequence == token { busy = false } }
        do {
            try check(token)
            let reply = try await send(grant.scope.list())
            try check(token)
            let root = try grant.root(reply)
            guard grant.accepts(root), directory == nil || directory?.location == root else {
                clear(root.status == .available ? .denied : root.status)
                return
            }
            var listing = directory ?? LocationDirectory(root)
            let offset = listing.next ?? 0
            if deadline == nil { deadline = .now + .seconds(115) }
            let response = try await send(listing.request(.browse,offset:offset))
            try check(token)
            guard [.available,.partial,.empty].contains(response.status) else { clear(response.status); return }
            try listing.append(response,offset:offset)
            directory = listing
        } catch {
            if sequence == token { clear(error is CancellationError ? .expired : .unavailable) }
        }
    }

    func choose(_ item: FileLocationItem) async -> PageLocationPicks.Pick? {
        guard !busy, let directory, visible.contains(item) else { return nil }
        let token = sequence
        busy = true
        defer { if sequence == token { busy = false } }
        do {
            try check(token)
            let reply = try await send(grant.selection(item,in:directory))
            try check(token)
            guard reply.status == .available else { clear(reply.status); return nil }
            guard let handle = reply.selection, handle.wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  handle != item.id, let size = item.size else { throw ServerError.invalidResponse }
            return .init(grant:grant,row:.object(["handle":.string(handle),"name":.string(item.name),
                                                  "size":.number(Double(size)),"kind":.string("external")]))
        } catch {
            if sequence == token { clear(error is CancellationError ? .expired : .unavailable) }
            return nil
        }
    }
}

import AidesCore
import Foundation

enum FilesPage: Equatable {
    case organizer, device, grapher

    /// Identify a host presentation by its actual connector operations. Never
    /// allow an entry title, local alias or package ID to opt in a script.
    init?(operations: [ComponentJSON]) {
        let native = operations.filter {
            $0["execution"]?["adapter"] == .string("host") &&
            $0["execution"]?["version"]?.intValue == 1 && $0.strings("availability").contains("view")
        }
        if native.contains(where: { op in
            op.fieldID == "browse" && op["execution"]?["capability"] == .string("apple") &&
                op["execution"]?["profile"]?["id"] == .string("apple.files") &&
                op["execution"]?["action"] == .string("read")
        }) {
            // A dedicated Grapher connector shares the file browser and
            // approval flow, but must not turn into an all-locations page.
            let graphOnly = operations.count == 2 && native.contains { op in
                op.fieldID == "grapher" && op["execution"]?["capability"] == .string("apple") &&
                    op["execution"]?["profile"]?["id"] == .string("apple.files") &&
                    op["execution"]?["action"] == .string("execute")
            }
            self = graphOnly ? .grapher : .device
            return
        }
        let files = native.filter { $0["execution"]?["capability"] == .string("file") }
        let profiles = Set(files.compactMap { $0["execution"]?["profile"]?["id"]?.stringValue })
        guard profiles.isSuperset(of:["compare","plan"]),
              files.contains(where: { $0["execution"]?["action"] == .string("list") }) else { return nil }
        self = .organizer
    }
}

extension ComponentClient {
    func filesPage(_ page: ComponentJSON) -> FilesPage? {
        guard areaEnabled, pages("view").contains(page),
              let link = bindings.first(where: { $0["id"] == page["connector"] }),
              let item = installations.first(where: { $0["id"] == page["installation"] }),
              item.canJoinArea, isMember(item),
              let definition = item["connectors"]?[link.text("entry")] else { return nil }
        return FilesPage(operations:definition.items("operations"))
    }
}

struct LocationScope: Equatable {
    let workspace, area: UUID
    let project: UUID?
    struct GrapherSource: Equatable {
        let page, connector: String
    }
    var grapher: GrapherSource? = nil

    func list() -> FileLocationRequest { .init(workspace:workspace, area:area, project:project) }

    func authorized(_ reply: FileLocationReply) throws -> [FileLocation] {
        guard [.available,.empty].contains(reply.status),
              reply.locations.isEmpty == (reply.status == .empty),
              Set(reply.locations.map(\.id)).count == reply.locations.count,
              reply.locations.allSatisfy({ row in
                  row.id.workspace == workspace && row.id.area == area && row.id.project == project &&
                  !row.id.revision.isEmpty && (row.status == .available || row.actions.isEmpty)
              }) else { throw ServerError.invalidResponse }
        guard let grapher else { return reply.locations }
        return reply.locations.filter {
            $0.provider == .apple && $0.id.page.uuidString == grapher.page &&
                $0.id.binding.uuidString == grapher.connector &&
                $0.actions.isSubset(of:[.browse, .grapher])
        }
    }

    /// An approval can use a separate transfer View. Stay on the same
    /// connector and freeze the exact page through inspection and pickup.
    @MainActor func reviewPage(_ id: UUID, location: FileLocation, client: ComponentClient) throws -> ComponentJSON {
        guard client.catalog?["workspaceID"] == .string(workspace.uuidString),
              client.area == area, client.project == project,
              let page = client.pages("view").first(where: {
                  $0.fieldID == id.uuidString && $0.text("connector") == location.id.binding.uuidString
              }) else { throw CancellationError() }
        return page
    }
}

enum LocationSort: CaseIterable {
    case name, kind, size

    func order(_ values: [FileLocationItem]) -> [FileLocationItem] {
        values.sorted { lhs, rhs in
            switch self {
            case .kind where lhs.kind != rhs.kind: return lhs.kind < rhs.kind
            case .size where lhs.size != rhs.size: return (lhs.size ?? -1) > (rhs.size ?? -1)
            default: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }
}

/// A listing is a set of expiring, non-interchangeable tickets. There is no
/// secondary index or file URL and no identity deduplication by display name.
struct LocationDirectory {
    let location: FileLocation
    private(set) var path: [FileLocationItem] = []
    private(set) var items: [FileLocationItem] = []
    private(set) var query = ""
    private(set) var next: Int?
    private(set) var partial = false
    private(set) var moving: FileLocationItem?

    init(_ location: FileLocation) { self.location = location }

    static func validName(_ name: String) -> Bool {
        !name.trimmed.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
        name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\").union(.controlCharacters)) == nil &&
        !name.unicodeScalars.contains { $0.properties.isBidiControl }
    }

    mutating func enter(_ folder: FileLocationItem) throws {
        guard folder.kind == "folder", folder.actions.contains(.browse), items.contains(folder) else {
            throw ServerError.invalidResponse
        }
        path.append(folder)
        reset()
    }

    mutating func back(to depth: Int) throws {
        guard (0...path.count).contains(depth) else { throw ServerError.invalidResponse }
        path = Array(path.prefix(depth))
        reset()
    }

    mutating func reset(search: String = "") {
        query = search
        next = nil
        partial = false
        items.removeAll()
    }

    mutating func move(_ item: FileLocationItem?) throws {
        if let item {
            guard moving == nil, items.contains(item), item.actions.contains(.move),
                  location.actions.contains(.move) else { throw ServerError.invalidResponse }
        }
        moving = item
    }

    mutating func append(_ page: FileLocationReply, offset: Int) throws {
        guard [.available,.empty,.partial].contains(page.status), offset == (next ?? 0),
              page.next.map({ $0 > offset && $0 <= 10_000 }) ?? true,
              page.status != .empty || page.items.isEmpty, page.items.count <= 200,
              page.items.allSatisfy({ !$0.id.isEmpty && Self.validName($0.name) &&
                  $0.actions.isSubset(of:location.actions) && ["folder","file","package"].contains($0.kind) }),
              Set((items + page.items).map(\.id)).count == items.count + page.items.count else {
            throw ServerError.invalidResponse
        }
        items += page.items
        next = page.next
        partial = partial || page.status == .partial
    }

    func request(_ action: FileLocationAction, item: FileLocationItem? = nil,
                 name: String? = nil, offset: Int = 0) throws -> FileLocationRequest {
        guard location.status == .available, location.actions.contains(action),
              query.utf8.count <= 256, query.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw ServerError.invalidResponse
        }
        let target: FileLocationItem?
        switch action {
        case .browse, .mkdir:
            guard item == nil, path.last?.actions.contains(action) != false,
                  offset == 0 || (action == .browse && offset == next) else { throw ServerError.invalidResponse }
            target = path.last
        case .move:
            guard let moving, let folder = path.last, folder.actions.contains(.browse),
                  item == nil else { throw ServerError.invalidResponse }
            target = moving
        case .details, .versions, .preview, .download, .open, .grapher, .reveal, .rename:
            guard moving == nil, let item, items.contains(item), item.actions.contains(action),
                  action != .preview || (1...500).contains(offset) else { throw ServerError.invalidResponse }
            target = item
        case .select, .read, .create:
            // These belong exclusively to the host picker and copy gateway.
            throw ServerError.invalidResponse
        }
        if action == .rename || action == .mkdir {
            guard let name, Self.validName(name), name != target?.name || action == .mkdir else {
                throw ServerError.invalidResponse
            }
        }
        let scope = location.id
        return .init(workspace:scope.workspace, area:scope.area, project:scope.project,
                     reference:scope, action:action, item:target?.id, offset:offset,
                     query:action == .browse ? query : "", name:name,
                     destination:action == .move ? path.last?.id : nil)
    }
}

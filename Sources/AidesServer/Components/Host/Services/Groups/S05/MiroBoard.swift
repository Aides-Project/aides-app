import AidesCore
import Foundation

struct MiroBoard: Sendable {
    let revision: String
    let name: String
    let modified: String

    init(_ raw: CJ, scope: MiroScope) throws {
        guard raw["id"] == .string(scope.board), raw["team"]?["id"] == .string(scope.team),
              let title = raw["name"]?.stringValue else { throw ComponentAdapterError.denied }
        name = try MiroText.plain(title, limit: 1000)
        modified = raw["modifiedAt"]?.stringValue ?? ""
        revision = try scope.digest(.array([.string(title), raw["policy"] ?? .null, raw["permissions"] ?? .null,
                                           raw["owner"]?["id"] ?? .null, raw["project"]?["id"] ?? .null]))
    }
}

struct MiroPage: Sendable {
    var rows = [CJ]()
    var ids = Set<String>()
    var partial = false
}

struct MiroSnapshot: Sendable {
    let board: MiroBoard
    let items: [String:MiroItem]
    let version: String
    let rows: [CJ]
    let partial: Bool

    init(_ scope: MiroScope, board: MiroBoard, page: MiroPage, connectors: MiroPage) throws {
        var byID = [String:MiroItem]()
        var incomplete = page.partial || connectors.partial
        for isFrame in [true,false] {
            for raw in page.rows {
                let type = raw["type"]?.stringValue
                guard (type == "frame") == isFrame, ["frame","shape","sticky_note"].contains(type) else { continue }
                let parent = try MiroItem.parent(raw)
                guard parent == "canvas" || byID[parent]?.kind == "frame" else {
                    incomplete = true
                    continue
                }
                let item = try MiroItem(raw, scope: scope, parent: byID[parent])
                byID[item.id] = item
            }
        }
        var rows = try page.rows.compactMap { byID[try MiroScope.id($0["id"])]?.row }
        for raw in connectors.rows {
            let id = try MiroScope.id(raw["id"])
            guard !page.ids.contains(id), raw["type"] == nil || raw["type"] == .string("connector")
            else { throw ComponentAdapterError.invalid }
            guard let start = raw["startItem"]?["id"]?.stringValue, let end = raw["endItem"]?["id"]?.stringValue,
                  start != end, byID[start] != nil, byID[end] != nil else { continue }
            let shape = raw["shape"]?.stringValue ?? "straight"
            guard ["straight","curved","elbowed"].contains(shape) else { throw ComponentAdapterError.invalid }
            rows.append(.object(["kind":.string("connector"),"id":.string(id),"link":.string(scope.link(id)),
                                 "start":.string(start),"end":.string(end),"shape":.string(shape)]))
        }
        var budget = 900 << 10
        for (index,row) in rows.enumerated() {
            budget -= try JSONEncoder().encode(row).count + 1
            if budget < 0 {
                rows = Array(rows.prefix(index))
                incomplete = true
                break
            }
        }
        self.board = board
        items = byID
        self.rows = rows
        partial = incomplete
        version = try scope.digest(.array([.string(board.revision),.string(board.modified),
            .array(byID.values.map(\.version).sorted().map(CJ.string))]))
    }
}

enum MiroWire: Sendable {
    case get([String], [URLQueryItem])
    case create([String], CJ)
    case edit([String], CJ)
    case move(MiroPatch)
}

struct MiroAPI: Sendable {
    let scope: MiroScope
    let send: @Sendable (MiroWire) async throws -> CJ
    let confirm: @Sendable (MiroPatch, CJ) throws -> Void

    func metadata() async throws -> MiroBoard {
        try await MiroBoard(send(.get(scope.path, [])), scope: scope)
    }

    func page(_ collection: String) async throws -> MiroPage {
        let path = scope.path + [collection]
        let endpoint = try ServiceEndpoint(official: MiroScope.origin)
        var pages = try ServicePagination(initial: endpoint.url(segments: path), maxPages: 10)
        var query = [URLQueryItem(name: "limit", value: "50")]
        var page = MiroPage()
        for number in 1...10 {
            let result = try await send(.get(path, query))
            guard let rows = result["data"]?.arrayValue, rows.count <= 50,
                  result["size"] == nil || result["size"]?.intValue == rows.count
            else { throw ComponentAdapterError.invalid }
            for row in rows {
                let id = try MiroScope.id(row["id"])
                guard page.ids.insert(id).inserted else { throw ComponentAdapterError.conflict }
                page.rows.append(row)
            }
            guard let token = result["cursor"], token != .null else { break }
            guard let cursor = token.stringValue, cursor.utf8.count <= 2048,
                  cursor.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ServiceTransportError.pagination }
            if number == 10 { page.partial = true; break }
            try pages.advance(cursor: cursor)
            query = [query[0], URLQueryItem(name: "cursor", value: cursor)]
        }
        return page
    }

    func result(_ status: String, rows: [CJ] = [], fields: [String:CJ] = [:]) -> CJ {
        .object(fields.merging(["resource":.string(scope.resource),"status":.string(status),
                               "items":.array(rows),"asOf":.string(Date.now.ISO8601Format())]) { _,new in new })
    }

    func runRead() async throws -> CJ {
        guard ["board","count"].contains(scope.operation) else { throw ComponentAdapterError.denied }
        do {
            return try await visibleBoard()
        } catch let delay as MiroThrottle {
            return result("rateLimited", fields: ["retryAfter":.int(delay.seconds)])
        } catch let error as ServiceTransportError where [.timeout,.connection].contains(error) {
            return result("offline")
        }
    }

    private func visibleBoard() async throws -> CJ {
        let board = try await metadata()
        let page = try await page("items")
        let links = try await scope.operation == "count" ? MiroPage() : self.page("connectors")
        // A team transfer or a policy change during pagination invalidates
        // the entire result, including the count in a previously visible frame.
        let latest = try await metadata()
        guard latest.revision == board.revision else { throw ComponentAdapterError.denied }
        let changed = latest.modified != board.modified
        if scope.operation == "count" {
            let frame = try MiroScope.frame(scope.input["frame"])
            guard frame == "canvas" || page.rows.contains(where: { $0["type"] == .string("frame") && $0["id"] == .string(frame) })
            else { throw ComponentAdapterError.denied }
            let count = try page.rows.filter { try MiroItem.parent($0) == frame }.count
            return result(page.partial || changed ? "partial" : (count == 0 ? "empty" : "ok"),
                          fields: ["count":.int(count),"frame":.string(frame)])
        }
        let snapshot = try MiroSnapshot(scope, board: board, page: page, connectors: links)
        var fields: [String:CJ] = ["team":.string(scope.team),"board":.string(scope.board),"name":.string(board.name),
                                   "link":.string(scope.link)]
        if !snapshot.partial && !changed { fields["boardVersion"] = .string(snapshot.version) }
        let status = snapshot.partial || changed ? "partial" : (snapshot.rows.isEmpty ? "empty" : "ok")
        return result(status, rows: snapshot.rows, fields: fields)
    }
}

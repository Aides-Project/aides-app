import AidesCore
import Foundation

/// One approved write at most. The transport owns credentials, late revocation
/// and unknown-delivery handling. No provider response can choose a destination.
struct ReaderClient: Sendable {
    typealias Send = @Sendable (ServiceCommand, [String], [URLQueryItem]) async throws -> ServiceResponse
    let generation: UUID
    let send: Send

    func request(_ command: ServiceCommand, path: [String], query: [URLQueryItem] = []) async throws -> (Int, CJ) {
        try Task.checkCancellation()
        try await ReaderGate.shared.check(generation)
        let response = try await send(command, path, query)
        switch response.status {
        case 200, 201:
            guard let data = try? ComponentJSONDocument.decode(response.body, path:"reader") else {
                throw ComponentAdapterError.invalid
            }
            return (response.status, data)
        case 400: throw ComponentAdapterError.invalid
        case 401, 402, 403: throw ComponentAdapterError.denied
        case 404, 409, 412: throw ComponentAdapterError.conflict
        case 429, 503:
            await ReaderGate.shared.pause(generation, seconds: response.retryAfter ?? 60)
            throw ComponentAdapterError.unavailable
        default: throw ComponentAdapterError.failed
        }
    }

    func list(_ input: CJ, limit: Int = 10) async throws -> ReaderPage {
        let query = try ReaderPage.query(input, limit:limit)
        let (status, data) = try await request(.get, path:["list"], query:query)
        guard status == 200 else { throw ComponentAdapterError.invalid }
        let page = try ReaderPage(data, generation:generation, limit:limit)
        if let next = page.next, next == input["pageCursor"]?.stringValue { throw ComponentAdapterError.conflict }
        for doc in page.documents {
            if let id = input["id"]?.stringValue, !id.isEmpty, id != doc.id { throw ComponentAdapterError.invalid }
            if let location = input["location"]?.stringValue, !["","all",doc.location].contains(location) {
                throw ComponentAdapterError.invalid
            }
        }
        return page
    }

    func documents(_ input: CJ) async throws -> CJ {
        let page = try await list(input)
        return .object(["items":.array(page.documents.map { .object($0.row) }),
                        "nextPageCursor":.string(page.next ?? ""), "skipped":.int(page.skipped),
                        "source":.string("Readwise Reader"), "asOf":.string(Date.now.ISO8601Format())])
    }

    func document(_ id: String) async throws -> ReaderDocument {
        let page = try await list(.object(["id":.string(id)]),limit:1)
        guard let doc = page.documents.first, page.next == nil else { throw ComponentAdapterError.conflict }
        return doc
    }

    func save(_ input: CJ) async throws -> CJ {
        let url = try ReaderDocument.link(input["url"]?.stringValue ?? "")
        let (status, data) = try await request(.post(.object(["url":.string(url)])), path:["save"])
        guard let id = data["id"]?.stringValue, ReaderDocument.validID(id) else { throw ComponentAdapterError.unknown }
        let doc = try await document(id)
        guard doc.sourceURL?.utf8.elementsEqual(url.utf8) == true else { throw ComponentAdapterError.unknown }
        var receipt = doc.row
        receipt["existing"] = .bool(status == 200)
        return .object(receipt)
    }

    func update(_ input: CJ, operation: String) async throws -> CJ {
        guard let id = input["id"]?.stringValue, ReaderDocument.validID(id),
              let observed = input["version"]?.stringValue else { throw ComponentAdapterError.invalid }
        let body: CJ
        switch operation {
        case "readermove":
            guard let location = input["location"]?.stringValue, ["later","archive"].contains(location) else {
                throw ComponentAdapterError.invalid
            }
            body = .object(["location":.string(location)])
        case "readerretag":
            guard let tags = input["tags"]?.stringValue else { throw ComponentAdapterError.invalid }
            body = .object(["tags":.array(try ReaderDocument.names(tags).map(CJ.string))])
        default: throw ComponentAdapterError.denied
        }
        let previous = try await document(id)
        let draft = SyncDraft(id:id, baseVersion:observed, content:body)
        try draft.compare(remote:.object(previous.row),version:previous.version).requireUnchanged()
        if body["tags"] != nil, !previous.canRetag { throw ComponentAdapterError.denied }
        // Reader has no conditional PATCH. Compare just before the mutation,
        // change the selected field only, then verify its actual stored value.
        let (status, receipt) = try await request(.patch(body), path:["update",id])
        guard status == 200, receipt["id"] == .string(id) else { throw ComponentAdapterError.unknown }
        let after = try await document(id)
        guard body["location"].map({ $0 == .string(after.location) }) != false,
              body["tags"].map({ $0.strings.sorted() == after.tags }) != false else {
            throw ComponentAdapterError.unknown
        }
        return .object(after.row)
    }
}

actor ReaderGate {
    static let shared = ReaderGate()
    private var deadlines = [UUID:ContinuousClock.Instant]()
    private var writing = Set<UUID>()

    func check(_ generation: UUID) throws {
        if let deadline = deadlines[generation], deadline > .now { throw ComponentAdapterError.unavailable }
    }

    func pause(_ generation: UUID, seconds: Int) {
        deadlines = deadlines.filter { $0.value > .now }
        let until = ContinuousClock.now.advanced(by:.seconds(min(86400, max(1,seconds))))
        deadlines[generation] = max(until,deadlines[generation] ?? until)
    }

    func write(_ client: ReaderClient, operation: String, input: CJ) async throws -> CJ {
        guard writing.insert(client.generation).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(client.generation) }
        if operation == "readersave" { return try await client.save(input) }
        return try await client.update(input,operation:operation)
    }
}

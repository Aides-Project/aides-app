import AidesCore
import Foundation

enum EcoN17: ServiceAdapter {
    private static func route(_ id: String, _ keys: Set<String>) -> ServiceRoute {
        let search = id == "search", widget = id == "latest"
        return ServiceRoute(profile: "sec", operation: id, action: "read",
            origin: search ? "https://www.sec.gov" : "https://data.sec.gov",
            endpoint: search ? .publicAPI("https://www.sec.gov") : .publicAPI("https://data.sec.gov"),
            methods: [], scopes: [], callers: widget ? ["widget"] : ["agent","view"], inputs: keys,
            requiresResource: widget,
            uses: widget ? [.display] : id == "compare" ? [.display,.localModel,.storage] : [.display,.localModel])
    }

    static let routes = [
        route("search", ["query","offset"]),
        route("filings", ["cik","form","from","through","year","offset"]),
        route("latest", []),
        route("compare", ["cik","metric","year","basis"]),
        route("review", ["cik","metric","year","offset"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, operation = session.route.operation
        guard let fields = request.input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              request.caller != "agent" || request.localModel == true else { throw ComponentAdapterError.denied }
        var input = fields.compactMapValues(\.stringValue)
        if operation == "latest" {
            guard let selection = request.selector, request.settings["resources"]?.strings == [selection] else {
                throw ComponentAdapterError.denied
            }
            input["cik"] = selection
        }
        let client = SECClient(operation:operation, input:input) { path, limit in
            let agent = try SECReadWindow.identity(ProcessInfo.processInfo.environment["AIDES_SEC_CONTACT"])
            return try await SECReadWindow.shared.read(path:path, limit:limit) {
                try await session.send(.get, path:path, headers:["Accept":"application/json","User-Agent":agent],
                                       limit:limit)
            }
        }
        let result = try await client.run()
        try await session.check()
        let bytes = try JSONEncoder().encode(result)
        guard bytes.count <= 32_768 else { throw ComponentAdapterError.limit }
        if request.caller == "agent" {
            _ = try ContentUse.screen(String(decoding:bytes, as:UTF8.self), local:true)
        }
        return result
    }
}

/// All SEC origins, devices and bindings of one server share a single lane.
/// Only the public ticker dictionary is memoized. No search term, company
/// choice, report or per-user response lives in this cache.
actor SECReadWindow {
    static let shared = SECReadWindow()
    private var ticker: (Date,Data)?
    private var busy = false
    private var next = ContinuousClock.now
    private var retry = Date.distantPast

    static func identity(_ contact: String?) throws -> String {
        guard let contact, contact.utf8.count <= 190,
              contact.wholeMatch(of: /[A-Za-z0-9_.+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) != nil,
              !contact.contains(".."), !contact.lowercased().contains("@example."),
              ![".test",".invalid",".example",".localhost"].contains(where:contact.lowercased().hasSuffix)
        else { throw EDGAR.Failure.unidentified }
        return "Aides/CompanyResearch \(contact)"
    }

    func read(path: [String], limit: Int, send: @Sendable () async throws -> ServiceResponse) async throws -> Data {
        try Task.checkCancellation()
        guard Date.now >= retry else { throw EDGAR.Failure.rateLimited }
        let dictionary = path == ["files","company_tickers.json"]
        if dictionary, let ticker, ticker.0 > .now { return ticker.1 }
        guard !busy else { throw EDGAR.Failure.rateLimited }
        busy = true
        defer { busy = false; next = .now.advanced(by: .milliseconds(500)) }
        if next > .now { try await Task.sleep(until:next,clock:.continuous) }
        try Task.checkCancellation()
        let reply: ServiceResponse
        do { reply = try await send() }
        catch ServiceTransportError.limit {
            retry = Date.now.addingTimeInterval(60)
            throw EDGAR.Failure.limit
        } catch is ServiceTransportError { throw EDGAR.Failure.unavailable }
        switch reply.status {
        case 401,403,429,503:
            retry = Date.now.addingTimeInterval(max(600,Double(reply.retryAfter ?? 0)))
            throw reply.status == 401 || reply.status == 403 ? EDGAR.Failure.denied : EDGAR.Failure.rateLimited
        case 404: throw EDGAR.Failure.missing
        case 200: break
        default: throw EDGAR.Failure.unavailable
        }
        guard reply.body.count <= limit else { throw EDGAR.Failure.limit }
        guard reply.headers["content-encoding"]?.lowercased() ?? "identity" == "identity",
              reply.headers["content-type"]?.split(separator:";").first?.lowercased() == "application/json",
              reply.headers["content-length"].map({ Int($0) == reply.body.count }) ?? true else {
            throw EDGAR.Failure.invalid
        }
        if dictionary {
            _ = try EDGAR.issuers(reply.body)
            ticker = (Date.now.addingTimeInterval(3600),reply.body)
        }
        return reply.body
    }
}

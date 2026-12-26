import AidesCore
import Foundation

enum USDARequest: Sendable {
    case search(String, page: Int)
    case detail(String)

    init(operation: String, input: CJ) throws {
        guard let args = input.objectValue, args.values.allSatisfy({ $0.stringValue != nil })
        else { throw ComponentAdapterError.invalid }
        switch operation {
        case "search":
            let raw = args["page"]?.stringValue ?? ""
            guard Set(args.keys).isSubset(of: ["query", "page"]),
                  let page = Int(raw.isEmpty ? "1" : raw), (1...999_999).contains(page),
                  raw.isEmpty || raw == String(page),
                  let name = args["query"]?.stringValue, name.unicodeScalars.count <= 120,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw ComponentAdapterError.invalid }
            self = .search(name.trimmingCharacters(in: .whitespaces), page: page)
        case "detail":
            guard args.count == 1, let id = args["fdcId"]?.stringValue,
                  let n = Int32(id), n > 0, String(n) == id else { throw ComponentAdapterError.invalid }
            self = .detail(id)
        default: throw ComponentAdapterError.denied
        }
    }

    private static let pageSize = 8

    func fetch(quota: USDAQuota,
               exchange: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse) async throws -> CJ {
        try Task.checkCancellation()
        if let delay = await quota.waitSeconds() { return result("rateLimited", retry: delay) }
        let response: ServiceResponse
        do {
            switch self {
            case .search(let name, let page):
                response = try await exchange(["foods", "search"], [
                    .init(name: "query", value: name), .init(name: "pageNumber", value: String(page)),
                    .init(name: "pageSize", value: String(Self.pageSize))
                ])
            case .detail(let id): response = try await exchange(["food", id], [])
            }
        } catch let error as ServiceTransportError where [.connection, .timeout].contains(error) {
            try Task.checkCancellation()
            return result("offline")
        }
        await quota.observe(response)
        try Task.checkCancellation()
        switch response.status {
        case 401, 403: return result("restricted")
        case 404: return result("notFound")
        case 429: return result("rateLimited", retry: await quota.waitSeconds() ?? 1)
        case 500...599: return result("unavailable")
        case 200: break
        default: throw ComponentAdapterError.failed
        }
        guard let root = try? ComponentJSONDocument.decode(response.body, path: "usda",
                    unsignedNumberKeys: ["fdcId", "currentPage", "totalPages"]) else { throw ComponentAdapterError.invalid }
        switch self {
        case .detail(let id):
            let item = try USDAFood.detail(root, expected: id)
            let complete = (USDAFood.nutrients + ["published"]).allSatisfy { item[$0] != nil }
            return result(complete ? "ok" : "partial", foods: [.object(item)])
        case .search(_, let page):
            guard let rows = root["foods"]?.arrayValue, rows.count <= Self.pageSize,
                  let total = root["totalPages"]?.intValue, total >= 0,
                  root["currentPage"]?.intValue == page,
                  rows.isEmpty || total >= page else { throw ComponentAdapterError.invalid }
            guard !rows.isEmpty else {
                guard total < page else { throw ComponentAdapterError.invalid }
                return result("empty")
            }
            var seen = Set<String>(), partial = false
            let foods = try rows.map { row -> CJ in
                let id = try USDAFood.identifier(row["fdcId"])
                let item = try USDAFood.fields(row)
                guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
                if item["published"] == nil { partial = true }
                return .object(item)
            }
            let more = page < total && page < 999_999
            return result(partial || (page < total && !more) ? "partial" : "ok",
                          foods: foods, next: more ? String(page + 1) : nil)
        }
    }

    private func result(_ status: String, foods: [CJ] = [], next: String? = nil, retry: Int? = nil) -> CJ {
        var summary: [String:CJ] = [
            "source": .string("USDA FoodData Central"), "asOf": .string(Date.now.ISO8601Format()),
            "status": .string(status)
        ]
        if let next { summary["nextPage"] = .string(next) }
        if let retry { summary["retryAfter"] = .int(retry) }
        return .object(["summary": .array([.object(summary)]), "foods": .array(foods)])
    }
}

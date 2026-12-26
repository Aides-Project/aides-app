import AidesCore
import Foundation

/// Read one live connection at a time. Identity and generation are checked by
/// ServiceSession; a remote unlink/relink additionally changes the connection id.
struct XeroReader: Sendable {
    struct Request: Sendable {
        let path: [String]
        let query: [URLQueryItem]
        let headers: [String:String]
    }

    enum Failure: Error {
        case disconnected, forbidden, limited(Int), unavailable
    }

    struct Payload {
        let json: CJ
        let data: Data
    }

    struct Connection {
        let id: String
        let tenant: String
        let name: String
    }

    let scope: XeroScope
    let send: @Sendable (Request) async throws -> ServiceResponse

    func run(_ read: (String) async throws -> [String:CJ]) async throws -> CJ {
        var output: [String:CJ]
        do {
            let directory = try await connections()
            if let tenant = scope.tenant {
                guard let connection = directory.first(where: { $0.tenant == tenant }) else { throw Failure.disconnected }
                output = try await read(connection.id)
                try await verify(connection.id)
                if scope.operation != "week" { output["tenant"] = .string(tenant) }
            } else {
                output = ["items": .array(directory.map {
                    .object(["id": .string($0.tenant), "name": .string($0.name)])
                })]
            }
        } catch Failure.disconnected {
            output = ["status": .string("disconnected")]
        } catch Failure.forbidden {
            output = ["status": .string("forbidden")]
        } catch Failure.limited(let seconds) {
            output = ["status": .string("rateLimited"), "retryAfter": .int(seconds)]
        } catch Failure.unavailable {
            output = ["status": .string("unavailable")]
        } catch let error as ServiceTransportError where [.timeout, .connection].contains(error) {
            output = ["status": .string("offline")]
        }
        try Task.checkCancellation()
        if output["items"] == nil { output["items"] = .array([]) }
        if output["status"] == nil { output["status"] = .string(output["items"] == .array([]) ? "empty" : "ok") }
        output["source"] = .string("xero")
        output["fetched"] = .string(Date.now.ISO8601Format())
        let result = CJ.object(output)
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return result
    }

    private func connections() async throws -> [Connection] {
        let response = try await get(Request(path: ["connections"], query: [], headers: ["accept": "application/json"]))
        // ComponentJSONDocument requires a top-level object; validate the original
        // array with a wrapper and separately reject injected sibling members.
        let data = Data(#"{"connections":"#.utf8) + response + Data("}".utf8)
        guard let root = try? ComponentJSONDocument.decode(data, path: "xero"), root.objectValue?.count == 1,
              let rows = root["connections"]?.arrayValue, rows.count <= 100 else { throw ComponentAdapterError.invalid }
        var ids = Set<String>(), tenants = Set<String>(), result = [Connection]()
        for row in rows {
            guard let id = row["id"]?.stringValue?.lowercased(), XeroScope.uuid(id), ids.insert(id).inserted,
                  let tenant = row["tenantId"]?.stringValue?.lowercased(), XeroScope.uuid(tenant),
                  tenants.insert(tenant).inserted, let type = row["tenantType"]?.stringValue,
                  ["ORGANISATION", "PRACTICE", "PRACTICEMANAGER"].contains(type)
            else { throw ComponentAdapterError.invalid }
            guard type == "ORGANISATION" else { continue }
            guard let name = row["tenantName"]?.stringValue,
                  !name.isEmpty, name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw ComponentAdapterError.invalid }
            result.append(.init(id: id, tenant: tenant, name: name))
        }
        return result
    }

    func verify(_ id: String) async throws {
        guard try await connections().contains(where: { $0.id == id && $0.tenant == scope.tenant })
        else { throw Failure.disconnected }
    }

    func accounting(_ query: [URLQueryItem]) async throws -> Payload {
        guard let tenant = scope.tenant else { throw ComponentAdapterError.denied }
        let path: [String]
        switch scope.operation {
        case "invoices", "payables", "week": path = ["Invoices"]
        case "invoice":
            guard let id = scope.invoice, query.isEmpty else { throw ComponentAdapterError.denied }
            path = ["Invoices", id]
        case "profit": path = ["Reports", "ProfitAndLoss"]
        default: throw ComponentAdapterError.denied
        }
        let data = try await get(Request(path: ["api.xro", "2.0"] + path, query: query,
            headers: ["accept": "application/json", "xero-tenant-id": tenant]))
        guard let root = try? ComponentJSONDocument.decode(data, path: "xero", unsignedNumberKeys:
                ["page", "pageSize", "pageCount", "itemCount"]),
              root["Status"] == nil || root["Status"] == .string("OK"),
              root["error"] == nil, root["errors"] == nil, root["Elements"] == nil, root["ErrorNumber"] == nil,
              root[scope.operation == "profit" ? "Invoices" : "Reports"] == nil
        else { throw ComponentAdapterError.invalid }
        return .init(json: root, data: data)
    }

    private func get(_ request: Request) async throws -> Data {
        try Task.checkCancellation()
        let response = try await send(request)
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401: throw Failure.disconnected
        case 403: throw Failure.forbidden
        case 429, 503: throw Failure.limited(max(5, response.retryAfter ?? 5))
        case 400, 404, 500...599: throw Failure.unavailable
        default: throw ComponentAdapterError.invalid
        }
        guard OAuthStandardService.isJSON(response), response.body.count <= 1 << 20
        else { throw ComponentAdapterError.invalid }
        return response.body
    }
}

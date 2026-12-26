import AidesCore
import Foundation

extension EcoN07 {
    static let origin = "https://api.linear.app"

    static func identity(_ proof: OAuthProof) async throws -> String {
        let endpoint = try ServiceEndpoint(official: origin + "/graphql")
        let response = try await proof.transport.send(endpoint, url: endpoint.url(), method: "POST",
            headers: ["Authorization": "Bearer " + proof.access, "Accept": "application/json",
                      "Content-Type": "application/json"],
            body: JSONEncoder().encode(CJ.object([
                "query": .string("query Viewer { viewer { id active app organization { id } } }")
            ])), limit: 65_536, timeout: 15, beforeWrite: proof.check)
        try await proof.check()
        return try LinearScope.subject(data(response))
    }

    /// A partial result is never usable, including in a write acknowledgement.
    static func data(_ response: ServiceResponse) throws -> CJ {
        if [401, 403, 404].contains(response.status) { throw ComponentAdapterError.denied }
        if response.status == 429 { throw ComponentAdapterError.limit }
        guard [200, 400].contains(response.status), OAuthStandardService.isJSON(response) else {
            throw ComponentAdapterError.unavailable
        }
        let root = try ComponentJSONDocument.decode(response.body, path: "linear", maxDepth: 24)
        if root["errors"]?.arrayValue?.contains(where: {
            $0["extensions"]?["code"] == .string("RATELIMITED")
        }) == true { throw ComponentAdapterError.limit }
        guard response.status == 200, root["error"] == nil,
              root["errors"] == nil || root["errors"] == .array([]),
              let data = root["data"], data.objectValue != nil else { throw ComponentAdapterError.failed }
        return data
    }
}

struct LinearScope: Sendable {
    let org: String
    let user: String
    let team: String
    var resource: String { org + "/" + team }

    static func uuid(_ text: String?) throws -> String {
        guard let text, UUID(uuidString: text)?.uuidString.lowercased() == text else {
            throw ComponentAdapterError.invalid
        }
        return text
    }

    static func subject(_ data: CJ) throws -> String {
        guard let viewer = data["viewer"], viewer["app"] == .bool(false),
              viewer["active"] == .bool(true) else { throw ComponentAdapterError.denied }
        return try uuid(viewer["organization"]?["id"]?.stringValue) + "/" + uuid(viewer["id"]?.stringValue)
    }

    init(subject: String, selector: String?, input: CJ, writing: Bool) throws {
        let person = subject.components(separatedBy: "/")
        let target = selector?.components(separatedBy: "/") ?? []
        guard person.count == 2, target.count == 2, person[0] == target[0],
              input["resource"] == selector.map(CJ.string) || (!writing && input["resource"] == nil)
        else { throw ComponentAdapterError.denied }
        org = try Self.uuid(person[0])
        user = try Self.uuid(person[1])
        team = try Self.uuid(target[1])
    }

    func validate(_ data: CJ) throws -> CJ {
        guard try Self.subject(data) == org + "/" + user, let node = data["team"],
              node["id"] == .string(team), node["organization"]?["id"] == .string(org),
              node["archivedAt"] == .null else { throw ComponentAdapterError.denied }
        return node
    }
}

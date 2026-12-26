import AidesCore
import Foundation

enum TraktIdentity {
    static let origin = "https://api.trakt.tv"

    static func headers(_ clientID: String) throws -> [String: String] {
        guard clientID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._~-]{0,255}/) != nil else {
            throw ComponentAdapterError.denied
        }
        return ["trakt-api-key": clientID, "trakt-api-version": "2", "Content-Type": "application/json"]
    }

    static func subject(_ settings: CJ) throws -> String {
        guard let uuid = settings["user"]?["ids"]?["uuid"]?.stringValue,
              uuid.wholeMatch(of: /[A-Za-z0-9_-]{16,128}/) != nil,
              settings["user"]?["deleted"] != .bool(true) else { throw ComponentAdapterError.denied }
        return uuid
    }

    static func verify(_ proof: OAuthProof, clientID: String) async throws -> String {
        let endpoint = try ServiceEndpoint(official: origin + "/users/settings")
        var fields = try headers(clientID)
        fields["Authorization"] = "Bearer " + proof.access
        let result = try await proof.transport.send(endpoint, url: endpoint.url(), method: "GET",
            headers: fields, limit: 128 << 10, timeout: 15, beforeWrite: proof.check)
        try await proof.check()
        guard result.status == 200, OAuthStandardService.isJSON(result),
              result.body.range(of: Data(proof.access.utf8)) == nil else { throw ComponentAdapterError.denied }
        let id = try subject(ComponentJSONDocument.decode(result.body, path: "trakt.settings", maxDepth: 16))
        guard !id.contains(proof.access) else { throw ComponentAdapterError.denied }
        return id
    }
}

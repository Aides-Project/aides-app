import AidesCore
import Foundation

enum TogglIdentity {
    /// Track can include api_token in /me. Validate the bound identity and
    /// discard the entire payload, including headers, inside the transport.
    static func project(_ reply: ServiceResponse, method: String, destination: String,
                        subject: String) throws -> ServiceResponse {
        struct Identity: Codable { let id: Int }
        guard method == "GET", destination == "https://api.track.toggl.com/api/v9/me",
              reply.status == 200, reply.body.count <= 128 << 10,
              (try? ComponentJSONDocument.decode(reply.body, path: "Track identity", unsignedNumberKeys: ["id"])) != nil,
              let user = try? JSONDecoder().decode(Identity.self, from: reply.body),
              user.id > 0, String(user.id) == subject else { throw ComponentAdapterError.denied }
        return ServiceResponse(status: 200, headers: [:], body: try JSONEncoder().encode(user))
    }
}

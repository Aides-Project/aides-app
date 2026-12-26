import AidesCore
import Foundation

/// Host vault payload. The login can be an email alias; only the OCS identity
/// is a DAV path segment. Never return this type or its secret to the client.
struct NextcloudCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private struct Payload: Codable {
        let uid: String
        let login: String
        let password: String
    }

    let uid: String
    let password: String
    let authorization: String
    let secret: String
    var description: String { "NextcloudCredential(redacted)" }
    var debugDescription: String { description }

    static func basic(login: String, password: String) throws -> String {
        try HostAccount.validate(login, limit: 512)
        try HostAccount.validate(password, limit: 1024)
        guard !login.contains(":"), !login.unicodeScalars.contains(where: {
            $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint
        }), password.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.denied }
        return "Basic " + Data((login + ":" + password).utf8).base64EncodedString()
    }

    init(uid: String, login: String, password: String) throws {
        try HostAccount.validate(uid, limit: 255)
        guard try WebDAVPath(uid).parts.count == 1, !uid.contains(password) else {
            throw ComponentAdapterError.denied
        }
        self.uid = uid
        self.password = password
        authorization = try Self.basic(login: login, password: password)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        secret = try encoder.encode(Payload(uid: uid, login: login, password: password)).base64EncodedString()
    }

    static func decode(_ secret: String, subject: String) throws -> Self {
        guard secret.utf8.count <= 8192, let data = Data(base64Encoded: secret),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.uid.utf8.elementsEqual(subject.utf8) else { throw ComponentAdapterError.denied }
        return try Self(uid: payload.uid, login: payload.login, password: payload.password)
    }

    /// Verify both HTTP and OCS envelope. A provider-level refusal may use HTTP 200.
    static func ocs(_ response: ServiceResponse, code: Int) throws -> CJ {
        guard response.status == 200,
              let value = try? JSONDecoder().decode(CJ.self, from: response.body),
              let ocs = value["ocs"], ocs["meta"]?["status"] == .string("ok"),
              ocs["meta"]?["statuscode"] == .int(code) else { throw ComponentAdapterError.denied }
        return ocs
    }

    func revoke(in site: ServiceInstance, transport: ServiceTransport,
                check: @escaping @Sendable () async throws -> Void) async throws {
        try await check()
        let url = try site.endpoint.url(segments: ["ocs", "v2.php", "core", "apppassword"])
        let result = try await transport.send(site.endpoint, url: url, method: "DELETE",
            headers: ["Accept":"application/json", "OCS-APIRequest":"true", "Authorization":authorization],
            limit: 65536, timeout: 15, beforeWrite: check)
        _ = try Self.ocs(result, code: 200)
    }
}

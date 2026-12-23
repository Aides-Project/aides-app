import AidesCore
import Foundation

/// The desktop Picker is a separate, online-only grant. The initiating
/// desktop receives the authorization URL, never the verifier or either token.
struct GoogleDrivePicker: Sendable {
    enum Response: Equatable, Sendable {
        case denied
        case selected(code: String, id: String)
    }

    static let path = "/oauth/googledrive-picker"
    static let scope = "https://www.googleapis.com/auth/drive.file"
    private let state = Host.token()
    private let verifier = Host.token()
    private let redirect: String
    let client: String

    static func reviewedClient() throws -> String {
        guard let review = GoogleDriveOAuth.reviewed, review.pickerEnabled else {
            throw ComponentAdapterError.unavailable
        }
        try review.validate()
        return review.clientID
    }

    init(port: Int) throws {
        guard (1024...65535).contains(port) else { throw ComponentAdapterError.invalid }
        client = try Self.reviewedClient()
        redirect = "http://127.0.0.1:\(port)" + Self.path
    }

    func authorization() throws -> URL {
        let fields = [
            "client_id":client, "response_type":"code", "redirect_uri":redirect,
            "scope":Self.scope, "state":state, "code_challenge":OAuthProvider.challenge(verifier),
            "code_challenge_method":"S256", "access_type":"online", "include_granted_scopes":"false",
            "prompt":"consent", "trigger_onepick":"true", "allow_folder_selection":"true", "allow_multiple":"false"
        ]
        let endpoint = try ServiceEndpoint(official:"https://accounts.google.com/o/oauth2/v2/auth")
        return try endpoint.url(query:fields.map { URLQueryItem(name:$0.key,value:$0.value) })
    }

    func parse(_ target: String) throws -> Response {
        guard target.utf8.count <= 12_288, target.hasPrefix(Self.path + "?"), !target.contains("#"),
              let parts = URLComponents(string:target.replacingOccurrences(of:"+",with:"%20"),encodingInvalidCharacters:false),
              let pairs = parts.queryItems else { throw ComponentAdapterError.denied }
        var fields = [String:String]()
        for pair in pairs {
            guard let value = pair.value, fields[pair.name] == nil,
                  value.rangeOfCharacter(from:.controlCharacters) == nil else { throw ComponentAdapterError.denied }
            fields[pair.name] = value
        }
        guard fields["state"] == state, fields["iss"] == nil || fields["iss"] == "https://accounts.google.com"
        else { throw ComponentAdapterError.denied }
        if fields["error"] != nil {
            guard fields["error"] == "access_denied",
                  Set(fields.keys).isSubset(of:["state","iss","error","error_description","error_uri"])
            else { throw ComponentAdapterError.denied }
            return .denied
        }
        guard Set(fields.keys).isSubset(of:["state","iss","code","scope","picked_file_ids","authuser","prompt","hd"]),
              fields["scope"] == Self.scope, let code = fields["code"], (1...8192).contains(code.utf8.count),
              code.utf8.allSatisfy({ (33...126).contains($0) }),
              let id = fields["picked_file_ids"], id.lowercased() != "root",
              id.wholeMatch(of:/[A-Za-z0-9_-]{1,200}/) != nil else { throw ComponentAdapterError.denied }
        return .selected(code:code,id:id)
    }

    /// Exchange the new code but never publish, refresh or revoke this grant.
    /// Revoking here could invalidate the user's existing Google connection.
    func verify(_ response: Response, existing: String, transport: ServiceTransport,
                check: @escaping @Sendable () async throws -> Void) async throws -> String {
        guard case let .selected(code,id) = response, client == (try Self.reviewedClient()) else {
            throw ComponentAdapterError.denied
        }
        let endpoint = try ServiceEndpoint(official:"https://oauth2.googleapis.com/token")
        let fields = ["client_id":client,"code":code,"code_verifier":verifier,
                      "redirect_uri":redirect,"grant_type":"authorization_code"]
        try await check()
        let start = ContinuousClock.now
        let token = try await transport.send(endpoint,url:endpoint.url(),method:"POST",
            headers:["Content-Type":"application/x-www-form-urlencoded","Accept":"application/json"],
            body:OAuthProvider.formBody(fields),limit:65_536,timeout:15,beforeWrite:check)
        try await check()
        let body = try Self.json(token)
        guard body["scope"] == .string(Self.scope), body["token_type"]?.text.lowercased() == "bearer",
              body["id_token"] == nil, body["refresh_token"] == nil,
              let access = body["access_token"]?.stringValue, access != existing,
              let seconds = body["expires_in"]?.intValue, (1...86400).contains(seconds) else {
            throw ComponentAdapterError.denied
        }
        try HostAccount.validate(access,limit:32_768)
        let recheck: @Sendable () async throws -> Void = {
            try await check()
            guard ContinuousClock.now < start + .seconds(seconds) else { throw ComponentAdapterError.denied }
        }

        let drive = try ServiceEndpoint(official:GoogleDriveOAuth.origin + "/drive/v3")
        func get(_ path: [String], _ query: [URLQueryItem], _ credential: String) async throws -> CJ {
            try await recheck()
            let reply = try await transport.send(drive,url:drive.url(segments:path,query:query),method:"GET",
                headers:["Authorization":"Bearer " + credential,"Accept":"application/json"],
                limit:16_384,timeout:15,beforeWrite:recheck)
            try await recheck()
            return try Self.json(reply)
        }
        let about = [URLQueryItem(name:"fields",value:"user(permissionId)")]
        let expected = try await get(["about"],about,existing)
        let actual = try await get(["about"],about,access)
        guard let subject = expected["user"]?["permissionId"]?.stringValue,
              subject.wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil,
              actual["user"]?["permissionId"] == .string(subject) else { throw ComponentAdapterError.denied }
        let file = try await get(["files",id], [
            URLQueryItem(name:"fields",value:"id,mimeType,trashed,isAppAuthorized"),
            URLQueryItem(name:"supportsAllDrives",value:"true")
        ],access)
        guard file["id"] == .string(id), file["trashed"] == .bool(false), file["isAppAuthorized"] == .bool(true),
              let mime = file["mimeType"]?.stringValue, !mime.isEmpty,
              !["application/vnd.google-apps.shortcut","application/vnd.google-apps.drive-sdk"].contains(mime),
              file["shortcutDetails"] == nil else { throw ComponentAdapterError.denied }
        return id
    }

    private static func json(_ response: ServiceResponse) throws -> CJ {
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"picker"), value["error"] == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }
}

import AidesCore
import Foundation

/// The desktop Picker is a separate, online-only grant. The initiating
/// desktop receives the authorization URL, never the verifier or either token.
struct GoogleDrivePicker: Sendable {
    struct AccountMismatch: Error {}

    enum Response: Equatable, Sendable {
        case denied
        case selected(code: String, id: String)
    }

    static let path = "/oauth/googledrive-picker"
    static let scope = "https://www.googleapis.com/auth/drive.file"
    private let state = Host.token()
    private let verifier = Host.token()
    private let redirect: String
    private let purpose: GoogleDrivePurpose?
    let office: OAuthProvider?
    private let callback: String
    let client: String

    private static func path(for purpose: GoogleDrivePurpose) -> String {
        purpose == .view ? path : "/oauth/googledriveagent-picker"
    }

    static func reviewedAgentClient() throws -> String {
        guard let review = GoogleDriveAgentReview.installed, review.pickerEnabled else {
            throw ComponentAdapterError.unavailable
        }
        try review.validate()
        return review.clientID
    }

    static func reviewedClient() throws -> String {
        guard let review = GoogleDriveOAuth.reviewed, review.pickerEnabled else {
            throw ComponentAdapterError.unavailable
        }
        try review.validate()
        return review.clientID
    }

    init(port: Int, purpose: GoogleDrivePurpose = .view) throws {
        guard (1024...65535).contains(port) else { throw ComponentAdapterError.invalid }
        self.purpose = purpose
        office = nil
        callback = Self.path(for:purpose)
        client = try purpose == .view ? Self.reviewedClient() : Self.reviewedAgentClient()
        redirect = "http://127.0.0.1:\(port)" + Self.path(for:purpose)
    }

    /// An installed, reviewed Office provider owns both grants. Picker itself
    /// accepts drive.file only. Never use a Drive or another product client.
    init(port: Int, office provider: OAuthProvider) throws {
        guard (1024...65535).contains(port) else { throw ComponentAdapterError.invalid }
        guard let product = GoogleOfficeFile(rawValue:provider.id),
              let review = provider.ecosystem, review.family == .google,
              review.scopeMap == ["file":Self.scope], review.requiredScopes == ["openid"],
              let registered = provider.registeredClientID else { throw ComponentAdapterError.unavailable }
        purpose = nil
        office = provider
        client = registered
        callback = product.callback
        redirect = "http://127.0.0.1:\(port)" + product.callback
    }

    func authorization() throws -> URL {
        var fields = [
            "client_id":client, "response_type":"code", "redirect_uri":redirect,
            "scope":Self.scope, "state":state, "code_challenge":OAuthProvider.challenge(verifier),
            "code_challenge_method":"S256", "access_type":"online", "include_granted_scopes":"false",
            "prompt":"consent", "trigger_onepick":"true", "allow_folder_selection":purpose == .view ? "true" : "false", "allow_multiple":"false"
        ]
        if let office { fields["mimetypes"] = GoogleOfficeFile(rawValue:office.id)?.mime }
        let endpoint = try ServiceEndpoint(official:"https://accounts.google.com/o/oauth2/v2/auth")
        return try endpoint.url(query:fields.map { URLQueryItem(name:$0.key,value:$0.value) })
    }

    func parse(_ target: String) throws -> Response {
        guard target.utf8.count <= 12_288, target.hasPrefix(callback + "?"), !target.contains("#"),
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
                check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        guard case let .selected(code,id) = response else { throw ComponentAdapterError.denied }
        if let office {
            guard let current = OAuthCoordinator.current.profile(origin:office.origin,declaration:office.id),
                  current.sameAuthorization(as:office) else { throw ComponentAdapterError.denied }
        } else if purpose != .view || (try? Self.reviewedClient()) != client {
            throw ComponentAdapterError.denied
        }
        let (access,start,seconds) = try await exchange(code,transport:transport,check:check)
        guard access != existing else { throw ComponentAdapterError.denied }
        let recheck: @Sendable () async throws -> Void = {
            try await check()
            guard ContinuousClock.now < start + .seconds(seconds) else { throw ComponentAdapterError.denied }
        }
        return try await verifySelection(id,access:access,existing:existing,transport:transport,recheck:recheck)
    }

    /// Desktop Picker forbids openid. Neither its unverified account nor its
    /// callback ID can identify an Aides connection or establish MCP access.
    /// Discard the one-use grant. Only a separately authenticated, approved
    /// search_files result can create an Agent reference.
    func submitAgentGrant(_ response: Response, transport: ServiceTransport,
                          check: @escaping @Sendable () async throws -> Void) async throws {
        guard purpose == .agent, case let .selected(code,_) = response,
              client == (try Self.reviewedAgentClient()) else { throw ComponentAdapterError.denied }
        _ = try await exchange(code,transport:transport,check:check)
    }

    private func exchange(_ code: String, transport: ServiceTransport,
                          check: @escaping @Sendable () async throws -> Void) async throws -> (String,ContinuousClock.Instant,Int) {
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
              let access = body["access_token"]?.stringValue,
              let seconds = body["expires_in"]?.intValue, (1...86400).contains(seconds) else {
            throw ComponentAdapterError.denied
        }
        try HostAccount.validate(access,limit:32_768)
        guard ContinuousClock.now < start + .seconds(seconds) else { throw ComponentAdapterError.denied }
        return (access,start,seconds)
    }

    private func verifySelection(_ id: String, access: String, existing: String, transport: ServiceTransport,
                                 recheck: @escaping @Sendable () async throws -> Void) async throws -> CJ {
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
              let other = actual["user"]?["permissionId"]?.stringValue,
              other.wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil else { throw ComponentAdapterError.denied }
        guard subject == other else { throw AccountMismatch() }
        // This human-initiated setup check requests no content, links, owner
        // details or filenames. The MCP execution path never sees this grant.
        let metadata = "id,mimeType,trashed,isAppAuthorized"
        let query = [
            URLQueryItem(name:"fields",value:office == nil ? metadata : metadata + ",capabilities(canEdit,canModifyContent)"),
            URLQueryItem(name:"supportsAllDrives",value:"true")
        ]
        let file = try await get(["files",id],query,access)
        guard file["id"] == .string(id), file["trashed"] == .bool(false), file["isAppAuthorized"] == .bool(true),
              let mime = file["mimeType"]?.stringValue, GoogleDriveItem.supportedType(mime),
              file["shortcutDetails"] == nil else { throw ComponentAdapterError.denied }
        var result: [String:CJ] = ["selectedID":.string(id)]
        if let office {
            guard let product = GoogleOfficeFile(rawValue:office.id), mime == product.mime,
                  let canEdit = file["capabilities"]?["canEdit"]?.boolValue,
                  let canModify = file["capabilities"]?["canModifyContent"]?.boolValue else { throw ComponentAdapterError.denied }
            // Confirm the durable grant actually sees the same file and rights.
            let current = try await get(["files",id],query,existing)
            guard current["id"] == .string(id), current["mimeType"] == .string(product.mime),
                  current["trashed"] == .bool(false), current["isAppAuthorized"] == .bool(true),
                  current["capabilities"]?["canEdit"] == .bool(canEdit),
                  current["capabilities"]?["canModifyContent"] == .bool(canModify), current["shortcutDetails"] == nil
            else { throw ComponentAdapterError.denied }
            result["editable"] = .bool(canEdit && canModify)
        }
        return .object(result)
    }

    private static func json(_ response: ServiceResponse) throws -> CJ {
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"picker"), value["error"] == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }
}

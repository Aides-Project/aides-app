import AidesCore
import Foundation

enum OneDriveService: ServiceAdapter {
    static func route(_ name: String, _ inputs: Set<String>, action: String = "read",
                      scopes: Set<String> = [], callers: Set<String> = ["view","agent"]) -> ServiceRoute {
        .init(profile:"onedrive", operation:name, action:action, origin:OutlookOAuth.origin,
              endpoint:.official(OutlookOAuth.origin + "/v1.0"), methods:["oauth"],
              scopes:scopes.union(["drive.read"]), callers:callers, inputs:inputs.union(["resource"]))
    }

    static let selection: Set<String> = ["folder","id","version"]
    static let routes: [ServiceRoute] = [
        route("browse",["folder","query","offset"]),
        route("recent",[],callers:["view","agent","widget"]),
        route("details",selection),
        route("versions",selection),
        route("mkdir",["folder","folderVersion","name"],action:"create",scopes:["drive.write"]),
        route("rename",selection.union(["old","name"]),action:"update",scopes:["drive.write"]),
        route("move",selection.union(["old","destination","destinationVersion"]),action:"update",scopes:["drive.write"]),
        route("preview",selection.union(["page"]),scopes:["drive.download"],callers:["view"]),
        route("refresh",[],action:"refresh",scopes:["drive.sync"],callers:["automation"]),
        route("upload",["folder","folderVersion","handle","name","digest"],action:"create",
              scopes:["drive.write","drive.upload"],callers:["view"]),
        route("download",selection.union(["name","directory"]),action:"create",scopes:["drive.download"],callers:["view"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let drive = try OneDrive(session)
        do {
            try await drive.verifySubject()
            switch session.route.operation {
            case "browse","recent": return try await drive.browse()
            case "details","versions": return try await drive.details()
            case "mkdir","rename","move": return try await drive.change()
            case "refresh": return try await drive.refresh()
            case "upload": return try await drive.upload()
            case "download","preview": return try await drive.download()
            default: throw ComponentAdapterError.denied
            }
        } catch let issue as OneDriveFailure {
            guard session.route.action == "read", session.route.operation != "preview" else {
                throw issue.status == "restricted" ? ComponentAdapterError.denied : ComponentAdapterError.unavailable
            }
            return drive.result([],status:issue.status,retry:issue.retry)
        }
    }
}

struct OneDriveFailure: Error {
    let status: String
    var retry: Int?
}

struct OneDrive: Sendable {
    let session: ServiceSession
    let resource: String
    let drive: String
    let root: String
    let scope: String
    let subject: String
    var input: CJ { session.request.input }
    var folder: String { input["folder"]?.stringValue ?? "" }
    var operation: String { session.route.operation }
    var path: [String] { ["drives",drive,"items"] }

    init(_ session: ServiceSession) throws {
        let request = session.request, account = try session.principal()
        let identity = account.subject.components(separatedBy:":")
        guard account.entry == "onedrive", account.declaration == account.entry,
              request.binding.entry == account.entry, account.method == "oauth", account.origin == OutlookOAuth.origin,
              request.profile == "onedrive", request.operation["connection"] == .string("onedrive"),
              identity.count == 2, UUID(uuidString:identity[0])?.uuidString.lowercased() == identity[0],
              identity[1].wholeMatch(of:/[A-Za-z0-9-]{1,128}/) != nil,
              request.caller != "agent" || account.scopes.contains("drive.agent"),
              let selector = request.selector, request.settings["resources"]?.strings.contains(selector) == true,
              request.input["resource"] == .string(selector) ||
                request.input["resource"] == nil && ["read","refresh"].contains(request.action)
        else { throw ComponentAdapterError.denied }
        _ = try OneDriveOAuth.requested(account.scopes)
        let parts = selector.components(separatedBy:"/")
        guard parts.count == 2, parts.allSatisfy(Self.validID), parts[1].lowercased() != "root",
              request.input["folder"] == nil || request.input["folder"]?.stringValue != nil
        else { throw ComponentAdapterError.denied }
        self.session = session
        resource = selector
        drive = parts[0]
        root = parts[1]
        subject = identity[1]
        scope = try TaskBasis.fingerprint([account.id.uuidString, account.generation.uuidString,
            account.workspace.uuidString, account.installation.uuidString, account.subject,
            request.binding.id.uuidString, request.binding.generation?.uuidString ?? "",
            request.binding.area.uuidString, String(request.binding.version), selector])
    }

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of:/[A-Za-z0-9_!=-]{1,200}/) != nil
    }

    func verifySubject() async throws {
        let me = try checked(await session.send(.get,path:["me"],query:[.init(name:"$select",value:"id")],limit:16384))
        guard me["id"] == .string(subject) else { throw ComponentAdapterError.denied }
    }

    func checked(_ response: ServiceResponse, status: Int = 200) throws -> CJ {
        switch response.status {
        case 401,403: throw OneDriveFailure(status:"restricted")
        case 404,409,410,412: throw ComponentAdapterError.conflict
        case 429,503: throw OneDriveFailure(status:"rateLimited",retry:response.retryAfter)
        case 500...599: throw OneDriveFailure(status:"unavailable")
        default: return try OutlookOAuth.json(response,status:status)
        }
    }

    func result(_ rows: [CJ], version: String = "", status: String? = nil, retry: Int? = nil,
                directory: String? = nil, digest: String? = nil, next: Int? = nil) -> CJ {
        var fields: [String:CJ] = [
            "status":.string(status ?? (rows.isEmpty ? "empty":"ok")),
            "resource":.string(resource), "asOf":.string(Date.now.ISO8601Format()),
            "source":.string("OneDrive"), "folder":.string(directory ?? folder), "version":.string(version)
        ]
        if let retry { fields["retryAfter"] = .int(retry) }
        if let digest { fields["digest"] = .string(digest) }
        if ["view","widget"].contains(session.request.caller) { fields["summary"] = .array([.object(fields)]) }
        if let next { fields["next"] = .int(next) }
        fields["items"] = .array(rows)
        return .object(fields)
    }
}

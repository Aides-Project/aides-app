import AidesCore
import Foundation

enum GoogleDriveService: ServiceAdapter {
    private static let selection: Set<String> = ["folder","id","version"]
    private static let downloadFields = selection.union(["name","directory"])
    private static func route(_ name: String, _ fields: Set<String>, create: Bool = false,
                              scopes: Set<String> = []) -> ServiceRoute {
        .init(profile:"googledrive",operation:name,action:create ? "create":"read",
              origin:GoogleDriveOAuth.origin,endpoint:.official(GoogleDriveOAuth.origin),
              methods:["oauth"],scopes:scopes.union(["drive.list"]),callers:["view"],
              inputs:fields.union(["resource"]))
    }

    static let routes = [
        route("browse",["folder","query","offset"]),
        route("details",selection),
        route("preview",selection.union(["page"]),scopes:["drive.read"]),
        route("download",downloadFields,create:true,scopes:["drive.read"]),
        route("export",downloadFields.union(["format"]),create:true,scopes:["drive.read","drive.export"]),
        route("upload",["folder","folderVersion","name","handle","digest"],create:true,scopes:["drive.write"])
    ]

    static func requireView(_ account: HostAccount) throws {
        guard account.entry == "googledrive", account.declaration == account.entry,
              account.origin == GoogleDriveOAuth.origin, account.method == "oauth",
              account.endpoint == nil, !account.privateNetwork, !account.expired,
              GoogleDrivePurpose.view.permits(account.scopes) else { throw ComponentAdapterError.denied }
        guard let review = GoogleDriveOAuth.reviewed else { throw ComponentAdapterError.unavailable }
        try review.validate()
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let drive = try GoogleDrive(session)
        do {
            switch drive.operation {
            case "browse": return try await drive.browse()
            case "details":
                let item = try await drive.selection()
                return drive.result([item],version:item.version)
            case "preview","download","export","upload":
                let request = session.request
                let approval = await request.store.snapshot().components.receipts[request.id]
                guard approval?["status"] == .string("dispatching"),
                      approval?["binding"] == .id(request.binding.id), approval?["device"] == .id(request.device),
                      approval?["operation"] == .string(drive.operation) else { throw ComponentAdapterError.denied }
                return try await drive.transfer()
            default: throw ComponentAdapterError.denied
            }
        } catch let failure as DriveRefusal {
            guard ["browse","details"].contains(drive.operation) else { throw failure.error }
            return drive.result([],status:failure.status,retry:failure.retry)
        }
    }
}

struct GoogleDrive: Sendable {
    let session: ServiceSession
    let root, folder: String
    let catalog: GoogleDriveCatalog
    var input: CJ { session.request.input }
    var operation: String { session.route.operation }

    init(_ session: ServiceSession) throws {
        let account = try session.principal()
        try GoogleDriveService.requireView(account)
        let request = session.request
        guard request.caller == "view", request.localModel == nil, request.mailBasis == nil, request.conditional == nil,
              request.profile == "googledrive", request.operation["connection"] == .string("googledrive"),
              request.operation["availability"] == .array([.string("view")]),
              request.binding.entry == account.entry, request.binding.component == account.installation.uuidString,
              let root = request.selector, GoogleDriveItem.valid(root), request.settings["resources"] == .array([.string(root)]),
              request.input["resource"] == .string(root) || request.input["resource"] == nil && request.action == "read",
              let folder = (request.input["folder"] ?? .string("")).stringValue
        else { throw ComponentAdapterError.denied }
        self.session = session
        self.root = root
        self.folder = folder
        let scope = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,account.subject,root,request.binding.area.uuidString,
            request.binding.id.uuidString,request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        catalog = GoogleDriveCatalog(scope:scope) { path, query, limit in
            try GoogleDriveService.requireView(account)
            return try await session.send(.get,path:path,query:query,limit:limit)
        }
    }

    func result(_ items: [GoogleDriveItem], version: String = "", status: String = "ok",
                retry: Int? = nil, next: Int? = nil, canAdd: Bool? = nil, digest: String? = nil) -> CJ {
        var fields: [String:CJ] = [
            "status":.string(status),"folder":.string(folder),"version":.string(version),
            "resource":.string(root),"asOf":.string(Date.now.ISO8601Format()),"source":.string("Google Drive")
        ]
        fields["retryAfter"] = retry.map(CJ.int)
        fields["digest"] = digest.map(CJ.string)
        fields["summary"] = .array([.object(fields)])
        fields["items"] = .array(items.map { $0.row(folder:folder) })
        fields["next"] = next.map(CJ.int)
        fields["canAdd"] = canAdd.map(CJ.bool)
        return .object(fields)
    }

    func browse() async throws -> CJ {
        guard let offset = (input["offset"] ?? .int(0)).intValue, let query = (input["query"] ?? .string("")).stringValue
        else { throw ComponentAdapterError.invalid }
        let parent = try await catalog.resolve(root:root,folder:folder)
        let listing: GoogleDriveListing
        if parent.directory {
            listing = try await catalog.children(parent)
            guard try await catalog.resolve(root:root,folder:folder).version == parent.version
            else { throw ComponentAdapterError.conflict }
        } else {
            listing = .init(items:[parent])
        }
        let page = try listing.page(offset,query:query)
        let canAdd = try parent.canAdd && !listing.partial && session.principal().scopes.contains("drive.write") &&
            session.request.settings["operations"]?.strings.contains("upload") == true
        return result(page.items,version:parent.version,status:page.status,next:page.next,canAdd:canAdd)
    }

    func selection() async throws -> GoogleDriveItem {
        try await catalog.select(root:root,folder:folder,id:input.field("id"),version:input.field("version"))
    }
}

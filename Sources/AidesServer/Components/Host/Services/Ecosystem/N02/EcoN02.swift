import AidesCore
import Foundation

enum EcoN02: ServiceAdapter {
    static let origin = "https://api.zotero.org"
    static let routes: [ServiceRoute] = {
        let search: Set<String> = ["search","tag","doi","collection","start"]
        func route(_ operation: String, _ keys: Set<String>, _ action: String = "read",
                   scope: String? = nil, callers: Set<String> = ["view","agent"],
                   uses: Set<DataPurpose> = [.display,.localModel]) -> ServiceRoute {
            let anonymous = operation.hasPrefix("public")
            var scopes: Set<String> = anonymous ? [] : ["library.read"]
            if let scope { scopes.insert(scope) }
            return ServiceRoute(profile:"zotero",operation:operation,action:action,origin:origin,
                endpoint:anonymous ? .publicAPI("https://api.zotero.org") : .official(origin),
                methods:anonymous ? [] : ["token"],scopes:scopes,callers:callers,inputs:keys.union(["resource"]),uses:uses)
        }
        return [
            route("publiccollections",["start"]), route("publicsearch",search),
            route("publicitem",["id","style"]), route("collections",["start"]),
            route("search",search,callers:["view","agent","widget"]), route("item",["id","style"]),
            route("notes",["id","start"],scope:"notes.read",callers:["view"],uses:[.display]),
            route("attachments",["id","start"],scope:"attachments.read",callers:["view"],uses:[.display]),
            route("add",["title","doi","date","author","journal","collection","title2","doi2","date2","author2","journal2"],
                  "create",scope:"library.write"),
            route("edit",["id","version","title","date","journal","tag","collection","mode"],"update",scope:"library.write"),
            route("refresh",[],"refresh",callers:["automation"],uses:[.display,.storage,.automation,.index]),
            route("cached",["query"],callers:["view"],uses:[.display,.index])
        ]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, operation = session.route.operation
        let anonymous = operation.hasPrefix("public")
        guard request.binding.entry == (anonymous ? "publiclibrary" : "zotero"),
              !anonymous || request.settings["connection"] == nil else { throw ComponentAdapterError.denied }
        let writing = ["create","update"].contains(session.route.action)
        let library = try ZoteroLibrary(request.selector,input:request.input,writing:writing || operation == "refresh")
        guard let fields = request.input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }) else {
            throw ComponentAdapterError.invalid
        }
        let api = ZoteroAPI(library:library,input:request.input) { command,path,query,headers in
            let response = try await ZoteroThrottle.shared.perform {
                try await session.send(command,path:path,query:query,headers:headers)
            }
            if [400,401,403,404,429].contains(response.status) {
                switch command {
                case .patch, .postBatch: session.rejectSpecializedMutation()
                default: break
                }
            }
            return response
        }
        if operation == "cached" { return try await api.cached(session) }
        do {
            if !anonymous {
                let account = try session.principal()
                try await api.verify(subject:account.subject,operation:operation,writing:writing)
            }
            switch operation {
            case "collections", "publiccollections": return try await api.collections()
            case "search", "publicsearch": return try await api.search(widget:request.caller == "widget")
            case "item", "publicitem": return try await api.cite()
            case "notes", "attachments": return try await api.children(notes:operation == "notes")
            case "add", "edit": return try await ZoteroWrites.shared.perform(api,event:request.id,adding:operation == "add")
            case "refresh":
                return try await session.sync(queryVersion:ZoteroAPI.queryVersion,mode:.delta) { cursor in
                    try await api.delta(cursor)
                } project: { rows in .object(["count":.int(rows.count)]) }
            default: throw ComponentAdapterError.denied
            }
        } catch let issue as SyncFailure {
            if session.route.action == "refresh" { throw issue }
            throw ComponentAdapterError.unavailable
        } catch let issue as ServiceTransportError where issue == .timeout || issue == .connection {
            throw ComponentAdapterError.unavailable
        }
    }
}

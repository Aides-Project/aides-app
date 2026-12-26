import AidesCore
import Foundation
import Vapor

/// This setup step has no connector grant yet. It runs only in paired settings,
/// with the signed native browse authority. Never return files, shared entries,
/// raw paths, cursors or selectors for unselected folders.
struct DropboxChoices {
    typealias RPC = @Sendable ([String], CJ) async throws -> CJ

    struct Folder: Sendable {
        let title, selector, key: String
        var projection: CJ { .object(["title":.string(title),"id":.string(key)]) }
    }

    let folders: [Folder]
    let partial: Bool

    init(subject: String, scope: String, rpc: RPC) async throws {
        let identity = try await DropboxRoot.account(rpc(["users","get_current_account"],.null))
        guard identity.subject == subject else { throw ComponentAdapterError.denied }
        var cursor: String?, cursors = Set<String>(), seen = Set<String>(), names = Set<String>()
        var results = [Folder]()
        var limited = false
        for page in 1...10 {
            try Task.checkCancellation()
            let result: DropboxPage
            if let cursor {
                result = try await DropboxPage(rpc(["files","list_folder","continue"],.object(["cursor":.string(cursor)])))
            } else {
                result = try await DropboxPage(rpc(["files","list_folder"],.object([
                    "path":.string(""),"recursive":.bool(false),"include_mounted_folders":.bool(false),
                    "include_deleted":.bool(false),"include_non_downloadable_files":.bool(false),"limit":.int(100)
                ])))
            }
            for entry in result.entries {
                guard entry[".tag"] == .string("folder"), !DropboxItem.excluded(entry) else { continue }
                let folder = try DropboxItem(entry,scope:scope,tag:"folder")
                guard folder.lower.components(separatedBy:"/").count == 2,
                      folder.display.components(separatedBy:"/").count == 2,
                      seen.insert(folder.id).inserted, names.insert(folder.lower).inserted
                else { throw ComponentAdapterError.conflict }
                let selector = [subject,identity.namespace,folder.id].joined(separator:"/")
                let key = try TaskBasis.fingerprint([scope,selector,folder.version])
                results.append(Folder(title:folder.name,selector:selector,key:key))
                if results.count == 500 { limited = true; break }
            }
            if limited || !result.more { break }
            guard cursors.insert(result.cursor).inserted else { throw ComponentAdapterError.conflict }
            cursor = result.cursor
            if page == 10 { limited = true }
        }
        folders = results.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        partial = limited
    }

    func select(_ key: String) throws -> Folder {
        guard let folder = folders.first(where:{ $0.key == key }) else { throw ComponentAdapterError.conflict }
        return folder
    }
}

extension OperationGateway {
    private func dropboxAccount(_ input: CJ, device: UUID, state: ServerState) throws -> HostAccount {
        let principal = try policy.page(device,in:state)
        guard input["workspaceID"]?.uuid == principal.workspace,
              let revision = input["revision"]?.intValue, revision == state.contextRevision,
              let area = input["area"]?.uuid, let id = input["connection"]?.uuid,
              let installation = input["installation"]?.uuid,
              let package = state.installed?[installation.uuidString], package.installation == installation,
              package.generation != nil, package.manifest.id == "dropbox",
              let path = package.manifest.connectors?.first(where:{ $0.id == "dropbox" })?.entry,
              let body = package.definitions?[path],
              let browse = body["operations"]?.list.first(where:{ $0["id"] == .string("browse") }),
              browse["availability"]?.strings == ["view"],
              let profile = OAuthProvider.standardProfile(installation:installation,entry:"dropbox",in:state)?.standard,
              profile.native, profile.action(for:browse)?.uses.contains("display") == true,
              let row = state.components.connections[id] else { throw Abort(.conflict) }
        try state.requireMember(installation.uuidString,in:area)
        try package.requireClient(input)
        try state.checkConnection(row,id:id,operation:browse,definition:body)
        let account = try HostAccount.decode(row)
        guard account.id == id, account.installation == installation, !account.expired,
              account.entry == "dropbox", account.declaration == "dropbox", account.method == "oauth",
              account.origin == EcoN09.origin, EcoN09.metadata.isSubset(of:account.scopes)
        else { throw Abort(.forbidden) }
        return account
    }

    func dropboxChoices(_ input: CJ, device: UUID, service: AidesService) async throws -> CJ {
        try input.fields("action workspaceID revision installation area connection hostCapabilities selectedID","dropboxChoices")
        let chosen = input["selectedID"]?.stringValue
        guard input["action"] == .string("dropboxChoices"), let area = input["area"]?.uuid,
              input["selectedID"] == nil || chosen?.wholeMatch(of:/[a-f0-9]{64}/) != nil
        else { throw Abort(.badRequest) }
        let store = service.store, state = await store.snapshot()
        let account = try dropboxAccount(input,device:device,state:state)
        let scope = try state.dropboxChoiceScope(account,area:area,device:device)
        guard let package = state.installed?[account.installation.uuidString] else { throw Abort(.conflict) }
        try registry.verifyContents(package)
        let validate: @Sendable (ServerState) throws -> Void = { current in
            try Task.checkCancellation()
            guard try dropboxAccount(input,device:device,state:current) == account,
                  try current.dropboxChoiceScope(account,area:area,device:device) == scope
            else { throw Abort(.conflict) }
        }
        let check: @Sendable () async throws -> Void = { try validate(await store.snapshot()) }
        return try await AccountConnectionWork.shared.run(in:store,connection:account.id) {
            let auth = OAuthCoordinator.current
            let secret = try await auth.credential(account,host:service.host,store:store,check:check)
            let recheck: @Sendable () async throws -> Void = {
                try await check()
                let live = try HostAccountVault(host:service.host).read(account)
                guard !live.expired, live.version == secret.version, live.refreshPending != true
                else { throw Abort(.forbidden) }
            }
            let endpoint = try ServiceEndpoint(official:EcoN09.origin)
            let list = try await DropboxChoices(subject:account.subject,scope:scope) { path, body in
                try await recheck()
                let response = try await auth.transport.send(endpoint,url:endpoint.url(segments:["2"] + path),
                    method:"POST",headers:["Authorization":"Bearer " + secret.access,"Content-Type":"application/json"],
                    body:JSONEncoder().encode(body),limit:2 << 20,timeout:15,beforeWrite:recheck)
                try await recheck()
                let value = try DropboxAPI.decode(response)
                guard !value.containsCredential(secret.access),
                      secret.refresh.map({ !value.containsCredential($0) }) ?? true else { throw Abort(.forbidden) }
                return value
            }
            try await recheck()
            if let chosen {
                let folder = try list.select(chosen)
                let key = try TaskBasis.fingerprint([scope,folder.selector])
                try await store.update { current in
                    try validate(current)
                    current.context.driveChoices = current.context.driveChoices.filter { $0.value.expires > .now }
                    guard current.context.driveChoices.count < 512 else { throw Abort(.tooManyRequests) }
                    current.context.driveChoices[key] = .init(connection:account.id,fingerprint:key,directory:true)
                }
                try await recheck()
                return .object(["selectedID":.string(chosen),"resource":.string(folder.selector)])
            }
            return .object(["items":.array(list.folders.map(\.projection)),"partial":.bool(list.partial)])
        }
    }
}

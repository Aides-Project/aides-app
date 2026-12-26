import AidesCore
import Foundation

extension ResolvedFileLocation {
    var directory: String {
        guard let item else { return "" }
        return provider == .apple ? item.object : item.directory
    }

    /// Older attachment pickers expose a resource-only schema. Do not add
    /// unsupported paging fields or replay the first page as a continuation.
    static func hostListing(schema: CJ?, resource: String, offset: Int) throws -> CJ {
        let fields = schema?["properties"]
        let open = schema?["additionalProperties"] == .bool(true)
        var input = [String:CJ]()
        if fields?["resource"] != nil { input["resource"] = .string(resource) }
        if fields?["limit"] != nil || open {
            input["limit"] = .int(min(100,fields?["limit"]?["maximum"]?.intValue ?? 100))
        }
        if fields?["offset"] != nil || open { input["offset"] = .int(offset) }
        else if offset != 0 { throw ComponentAdapterError.invalid }
        return .object(input)
    }

    func browseInput(_ request: FileLocationRequest) throws -> CJ {
        guard item == nil || item?.actions.contains(.browse) == true,
              let operation = operations[.browse] else { throw ComponentAdapterError.denied }
        let fields = operation.definition["input"]?["properties"]
        var values: [String:CJ] = [:]
        switch provider {
        case .host:
            guard item == nil else { throw ComponentAdapterError.denied }
            return try Self.hostListing(schema:operation.definition["input"], resource:resource, offset:request.offset)
        case .apple:
            values = ["folder":.string(directory), "offset":.int(request.offset), "limit":.int(100), "query":.string(request.query)]
        case .webdav:
            values = ["path":.string(directory), "offset":.int(request.offset)]
        case .onedrive, .googledrive, .dropbox:
            values = ["resource":.string(resource), "folder":.string(directory), "query":.string(request.query)]
            if fields?["offset"] != nil { values["offset"] = .int(request.offset) }
            else if request.offset != 0 { throw ComponentAdapterError.invalid }
        }
        return .object(values)
    }

    func itemInput(_ request: FileLocationRequest, action:FileLocationAction,
                   target:ResolvedLocationItem?, rootVersion:String?) throws -> CJ {
        guard [.move,.rename,.mkdir,.preview,.details,.versions,.download,.reveal,.open,.grapher].contains(action),
              item?.actions.contains(action) == true || action == .mkdir && item == nil else {
            throw ComponentAdapterError.denied
        }
        if action == .mkdir || action == .rename {
            guard let name = request.name, ResolvedLocationItem.leaf(name) else { throw ComponentAdapterError.invalid }
        }
        if action == .move {
            guard let target, target.kind == "folder", target.actions.contains(.browse) else {
                throw ComponentAdapterError.denied
            }
        }
        var args: [String:CJ] = [:]
        switch provider {
        case .host:
            guard action == .preview, let item else { throw ComponentAdapterError.denied }
            args = ["handle":.string(item.object), "page":.int(max(1,request.offset))]
        case .apple:
            guard let item else { throw ComponentAdapterError.invalid }
            args = ["id":.string(item.object),"version":.string(item.version)]
        case .webdav:
            func join(_ parent: String, _ name:String) throws -> CJ {
                try .string(WebDAVPath(parent.isEmpty ? name : parent + "/" + name).text)
            }
            if action == .mkdir, let name = request.name {
                args = ["path":try join(directory,name)]
            } else if let item {
                args = ["path":.string(item.directory)]
                if action != .details { args["etag"] = .string(item.version) }
                if action == .move, let target { args["destination"] = try join(target.directory,item.name) }
                if action == .rename, let name = request.name { args["destination"] = try join(item.folder,name) }
                if action == .preview { args["page"] = .int(max(1,request.offset)) }
            }
        case .onedrive, .googledrive, .dropbox:
            args = ["resource":.string(resource)]
            if action == .mkdir, let name = request.name {
                guard let version = item?.version ?? rootVersion, !version.isEmpty else { throw ComponentAdapterError.conflict }
                args["folder"] = .string(directory)
                args["folderVersion"] = .string(version)
                args["name"] = .string(name)
            } else if let item {
                args["folder"] = .string(item.folder)
                args["id"] = .string(item.object)
                args["version"] = .string(item.version)
                if action == .preview { args["page"] = .int(max(1,request.offset)) }
                if action == .rename || action == .move { args["old"] = .string(item.name) }
                if action == .rename { args["name"] = request.name.map(CJ.string) }
                if action == .move, let target {
                    args["destination"] = .string(target.directory)
                    args["destinationVersion"] = .string(target.version)
                }
            }
        }
        return .object(args)
    }
}

enum FileLocationProjection {
    static func status(_ value: CJ) -> FileLocationStatus {
        switch value["status"]?.stringValue {
        case nil, "ok", "success", "verified": return .available
        case "restricted", "unauthorized", "revoked": return .denied
        case "rateLimited", "unsupported", "timeout", "interactiveRequired": return .unavailable
        default: return FileLocationStatus(rawValue:value["status"]?.text ?? "") ?? .failed
        }
    }

    static func page(_ output: CJ, resolved: ResolvedFileLocation, request: FileLocationRequest,
                     device: UUID, store: StateStore<ServerState>) async throws -> FileLocationReply {
        let status = status(output)
        guard [.available,.partial,.empty].contains(status) else { return .init(status:status) }
        guard let rows = output["items"]?.arrayValue, rows.count <= 200 else { throw ComponentAdapterError.invalid }
        switch resolved.provider {
        case .webdav:
            guard output["path"]?.stringValue?.utf8.elementsEqual(resolved.directory.utf8) == true else {
                throw ComponentAdapterError.denied
            }
        case .onedrive, .googledrive, .dropbox:
            guard output["resource"] == .string(resolved.resource),
                  output["folder"]?.stringValue?.utf8.elementsEqual(resolved.directory.utf8) == true,
                  resolved.item == nil || output["version"] == resolved.item.map({ .string($0.version) }) else {
                throw ComponentAdapterError.conflict
            }
        case .apple, .host: break
        }
        var next = output["next"]?.intValue
        if output["more"] == .bool(true) { next = output["offset"]?.intValue }
        if let next {
            guard (1...10000).contains(next), next > request.offset, !rows.isEmpty || status == .partial else { throw ComponentAdapterError.limit }
        } else if output["more"] == .bool(true) || output["next"] != nil { throw ComponentAdapterError.invalid }
        var values = [ResolvedLocationItem](), partial = status == .partial
        if next != nil, resolved.provider == .host, let schema = resolved.operations[.browse]?.definition["input"],
           schema["properties"]?["offset"] == nil, schema["additionalProperties"] != .bool(true) {
            next = nil
            partial = true
        }
        var seen = Set<String>()
        for row in rows {
            try Task.checkCancellation()
            if resolved.provider == .webdav && row["code"] != .int(200) { partial = true; continue }
            let value = try ResolvedLocationItem(row:row, provider:resolved.provider, folder:resolved.directory,
                                                 allowed:resolved.location.actions)
            guard seen.insert(value.object).inserted else { throw ComponentAdapterError.conflict }
            if request.query.isEmpty || value.name.range(of:request.query,options:[.caseInsensitive,.diacriticInsensitive]) != nil { values.append(value) }
        }
        let items: [FileLocationItem]
        if values.isEmpty { items = [] }
        else {
            let (rows, first) = try await store.update { [values] state in
                try resolved.check(in:state,device:device)
                let first = state.context.fileLocationTickets.isEmpty
                let rows = try state.context.fileLocationTickets.issue(
                    values, reference:resolved.location.reference, device:device, target:resolved.location.device)
                return (rows,first)
            }
            if first { FileLocationTickets.scheduleExpiry(in:store) }
            items = rows
        }
        return .init(status:partial ? .partial : items.isEmpty && next == nil ? .empty : .available,
                     items:items, next:next)
    }

    static func detail(_ output:CJ, provider:FileLocationProvider, item:ResolvedLocationItem?, action:FileLocationAction, ticket:String?) throws -> FileLocationReply {
        let status: FileLocationStatus = action == .details && output["kind"] != nil ? .available : Self.status(output)
        guard status == .available || status == .partial else { return .init(status:status) }
        if action == .preview {
            guard let preview = output["preview"] ?? output["contentPreview"], preview.objectValue != nil else {
                throw ComponentAdapterError.invalid
            }
            return .init(status:status,preview:preview)
        }
        if action == .versions {
            let revisions = output["items"]?.list ?? []
            let rows = try revisions.prefix(provider.versionLimit).map { row -> FileLocationItem in
                let version = try row.field("version")
                guard row["type"] == .string("version"), ResolvedLocationItem.leaf(version) else { throw ComponentAdapterError.invalid }
                return FileLocationItem(id:version,name:version,kind:"version",version:version,
                                        size:row["size"]?.intValue,actions:[])
            }
            return .init(status:revisions.count > rows.count ? .partial : status,items:rows)
        }
        if action == .details, let item, let ticket {
            let row = output["items"]?.list.first ?? output
            guard row["id"]?.stringValue == item.object || row["path"]?.stringValue?.utf8.elementsEqual(item.directory.utf8) == true,
                  (row["version"] ?? row["etag"]) == .string(item.version) else { throw ComponentAdapterError.conflict }
            let visible = item.visible(id:ticket)
            if provider == .apple {
                guard row["id"] == .string(item.object), visible.matchesDeviceDetails(row) else {
                    throw ComponentAdapterError.conflict
                }
            }
            return .init(status:status,items:[visible])
        }
        return .init(status:status)
    }
}

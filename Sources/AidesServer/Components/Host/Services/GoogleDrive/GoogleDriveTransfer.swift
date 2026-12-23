import AidesCore
import Foundation

extension GoogleDriveCatalog {
    static let uploadLimit = 5_000_000
    static let downloadLimit = 32 << 20

    /// Google Workspace documents have no blob content. An explicit export
    /// always uses the fixed files.export endpoint and the reviewed format.
    func bytes(_ entry: GoogleDriveItem, format: String? = nil, limit: Int = downloadLimit) async throws -> Data {
        let path = Self.files + [entry.id]
        if let format {
            guard entry.formats.contains(format), let mime = GoogleDriveItem.formats[format] else {
                throw ComponentAdapterError.denied
            }
            let response = try await read(path + ["export"],[.init(name:"mimeType",value:mime)],min(limit,10_000_000))
            try DriveRefusal.check(response)
            let type = response.headers["content-type"]?.split(separator:";").first?.lowercased()
            let prefix = format == "pdf" ? Data("%PDF-".utf8) : Data([0x50,0x4b,0x03,0x04])
            guard type == mime, response.body.starts(with:prefix), response.body.count <= min(limit,10_000_000)
            else { throw ComponentAdapterError.invalid }
            return response.body
        }
        guard let size = entry.size else { throw ComponentAdapterError.denied }
        guard size <= limit else { throw ComponentAdapterError.limit }
        let response = try await read(path,[Self.shared,.init(name:"alt",value:"media")],max(size,16_384))
        try DriveRefusal.check(response)
        guard response.body.count == size,
              entry.checksum.map({ ComponentAdapterHost.digest(response.body) == $0 }) != false
        else { throw ComponentAdapterError.conflict }
        return response.body
    }

    /// Validate the preview request before fetching any file content.
    func previewBytes(_ entry: GoogleDriveItem, page: Int) async throws -> Data {
        guard let limit = FilePreviewSupport.maximumBytes(for:entry.name),
              (1...500).contains(page),
              page == 1 || (entry.name as NSString).pathExtension.lowercased() == "pdf"
        else { throw ComponentAdapterError.unavailable }
        return try await bytes(entry,limit:min(limit,Self.downloadLimit))
    }

    func vacant(root: String, folder: String, name: String, version: String?) async throws -> GoogleDriveItem {
        _ = try GoogleDriveItem.leaf(name)
        guard !GoogleDriveItem.desktopReference(name) else { throw ComponentAdapterError.denied }
        let parent = try await resolve(root:root,folder:folder)
        guard parent.canAdd, parent.canList else { throw ComponentAdapterError.denied }
        guard version == nil || version == parent.version else { throw ComponentAdapterError.conflict }
        let current = try await children(parent)
        guard !current.partial else { throw ComponentAdapterError.unavailable }
        guard !current.items.contains(where:{ FileSaveDisk.folded($0.name) == FileSaveDisk.folded(name) }),
              try await resolve(root:root,folder:folder).version == parent.version
        else { throw ComponentAdapterError.conflict }
        return parent
    }

    func verify(_ reply: ServiceResponse, root: String, folder: String, parent: GoogleDriveItem,
                name: String, content: Data) async throws -> GoogleDriveItem {
        let entry = try GoogleDriveItem(DriveRefusal.json(reply),scope:scope)
        guard entry.name.utf8.elementsEqual(name.utf8), entry.parent == parent.id,
              entry.drive == parent.drive, entry.size == content.count,
              try await resolve(root:root,folder:folder).id == parent.id,
              try await metadata(entry.id).version == entry.version,
              try await bytes(entry,limit:Self.uploadLimit) == content,
              try await metadata(entry.id).version == entry.version
        else { throw ComponentAdapterError.unknown }
        let live = try await resolve(root:root,folder:folder)
        guard live.id == parent.id, live.drive == parent.drive else { throw ComponentAdapterError.unknown }
        let list = try await children(live)
        let matches = list.items.filter { FileSaveDisk.folded($0.name) == FileSaveDisk.folded(name) }
        guard !list.partial, matches.count == 1, matches.first?.version == entry.version
        else { throw ComponentAdapterError.unknown }
        return entry
    }
}

extension GoogleDrive {
    func create(name: String, version: String, data: Data) async throws -> GoogleDriveItem {
        guard operation == "upload", data.count <= GoogleDriveCatalog.uploadLimit else { throw ComponentAdapterError.limit }
        let parent = try await catalog.vacant(root:root,folder:folder,name:name,version:version)
        try GoogleDriveService.requireView(session.principal())
        let reply = try await session.createDriveFile(parent:parent.id,name:name,data:data)
        if [409,412].contains(reply.status) { throw ComponentAdapterError.conflict }
        do {
            return try await catalog.verify(reply,root:root,folder:folder,parent:parent,name:name,content:data)
        } catch {
            // The server may have committed the file. Never retry or delete it.
            throw ComponentAdapterError.unknown
        }
    }

    func transfer() async throws -> CJ {
        if operation == "upload" {
            let source = try await source()
            let bytes = try await HostFiles.read(local(),handle:input.field("handle"),limit:GoogleDriveCatalog.uploadLimit)
            let digest = ComponentAdapterHost.digest(bytes)
            guard bytes.count == source.size, input["digest"] == .string(digest) else { throw ComponentAdapterError.conflict }
            let item = try await create(name:source.name,version:input.field("folderVersion"),data:bytes)
            return result([item],version:item.version,status:"verified",digest:digest)
        }
        let entry = try await selection()
        let format = operation == "export" ? try input.field("format") : nil
        let name = try GoogleDriveItem.leaf(entry.name + (format.map { "." + $0 } ?? ""))
        if operation != "preview" {
            guard try input.field("name").utf8.elementsEqual(name.utf8) else { throw ComponentAdapterError.conflict }
            _ = try await destination()
        }
        if operation == "preview" {
            guard let page = (input["page"] ?? .int(1)).intValue else { throw ComponentAdapterError.invalid }
            let data = try await catalog.previewBytes(entry,page:page)
            _ = try await selection()
            let preview = try await FilePreviewHost.project(name:name,page:page,token:"inline",
                                                            check:{ try await session.check() }) { limit in
                guard data.count <= limit else { throw ComponentAdapterError.limit }
                return data
            }
            return .object(["name":.string(name),"kind":.string("staged"),"size":.int(data.count),
                            "mediaType":.string(entry.mime),"preview":preview])
        }
        let data = try await catalog.bytes(entry,format:format)
        _ = try await selection()
        return try await save(data,name:name)
    }
}

enum GoogleDriveUpload {
    static func multipart(parent: String, name: String, data: Data) throws -> ServicePlan {
        let boundary = "Aides-" + UUID().uuidString
        guard data.range(of:Data(boundary.utf8)) == nil else { throw ComponentAdapterError.conflict }
        let metadata = CJ.object(["name":.string(name),"parents":.array([.string(parent)]),
                                  "mimeType":.string("application/octet-stream")])
        var body = Data(("--" + boundary + "\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n").utf8)
        body.append(try JSONEncoder().encode(metadata))
        body.append(Data(("\r\n--" + boundary + "\r\nContent-Type: application/octet-stream\r\n\r\n").utf8))
        body.append(data)
        body.append(Data(("\r\n--" + boundary + "--\r\n").utf8))
        return ServicePlan(method:"POST",headers:["Content-Type":"multipart/related; boundary=" + boundary],
                           body:body,mutating:true)
    }
}

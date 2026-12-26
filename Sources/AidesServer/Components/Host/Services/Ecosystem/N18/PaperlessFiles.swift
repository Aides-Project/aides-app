import AidesCore
import CryptoKit
import Foundation

extension PaperlessAPI {
    static let byteLimit = 16 << 20
    static let formats = ["pdf":"application/pdf","jpg":"image/jpeg","jpeg":"image/jpeg","png":"image/png"]

    static func fileType(_ bytes: Data, name: String) throws -> String {
        guard (1...byteLimit).contains(bytes.count) else { throw ComponentAdapterError.limit }
        let ext = (name as NSString).pathExtension.lowercased()
        guard let mime = formats[ext] else { throw ComponentAdapterError.unavailable }
        switch mime {
        case "application/pdf" where bytes.starts(with:"%PDF-".utf8),
             "image/jpeg" where bytes.starts(with:[0xff,0xd8,0xff]),
             "image/png" where bytes.starts(with:[137,80,78,71,13,10,26,10]): return mime
        default: throw ComponentAdapterError.invalid
        }
    }

    func preview(check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        let raw = try await selected(), id = try Self.id(raw["id"])
        let files = try versions(raw), choice = try value("revision")
        guard let original = input["original"]?.boolValue, let page = input["page"]?.intValue, (1...500).contains(page)
        else { throw ComponentAdapterError.invalid }
        let revision = try choice.isEmpty ? files.first?["id"]?.intValue : Self.decimal(choice)
        let path = Self.docs + [String(id)]
        var query = [String:String]()
        if let revision {
            guard files.contains(where:{ $0["id"] == .int(revision) }) else { throw ComponentAdapterError.conflict }
            query["version"] = String(revision)
        }
        let meta = try await json(path + ["metadata"],query)
        if let revision {
            guard files.first(where:{ $0["id"] == .int(revision) })?["checksum"] == meta["original_checksum"]
            else { throw ComponentAdapterError.conflict }
        }
        guard original || meta["has_archive_version"] == .bool(true) else { throw ComponentAdapterError.unavailable }
        let mime = original ? try meta.field("original_mime_type") : "application/pdf"
        guard let ext = ["application/pdf":"pdf","image/jpeg":"jpg","image/png":"png"][mime],
              let size = meta[original ? "original_size" : "archive_size"]?.intValue,
              (1...Self.byteLimit).contains(size), page == 1 || ext == "pdf" else { throw ComponentAdapterError.limit }
        let name = "paperless-\(id)-\(revision ?? id)-" + (original ? "original." : "archive.") + ext
        query["original"] = original ? "true" : "false"
        let response = try await request(path + ["download"],query,limit:size)
        let data = response.body
        guard data.count == size, try Self.fileType(data,name:name) == mime else { throw ComponentAdapterError.conflict }
        // Compare the provider's legacy file checksum for interoperability.
        // HTTPS, tenant authority and version membership are checked separately.
        let checksum = try meta.field(original ? "original_checksum" : "archive_checksum").lowercased()
        let digest = checksum.count == 32
            ? Insecure.MD5.hash(data:data).map { String(format:"%02x",$0) }.joined()
            : ComponentAdapterHost.digest(data)
        guard checksum == digest else { throw ComponentAdapterError.conflict }
        let preview = try await FilePreviewHost.project(name:name,page:page,token:"inline",check:check) { limit in
            guard data.count <= limit else { throw ComponentAdapterError.limit }
            return data
        }
        _ = try await selected()
        return .object(["name":.string(name),"kind":.string("staged"),"size":.int(size),
                        "mediaType":.string(mime),"preview":preview])
    }
}

extension EcoN18 {
    static func source(_ session: ServiceSession) async throws -> (HostRequest, HostFile) {
        let r = session.request
        guard r.caller == "view", session.route.operation == "upload", r.action == "create",
              r.localModel == nil, r.mailBasis == nil, r.conditional == nil,
              let enabled = r.settings["operations"]?.strings, enabled.contains("read"), enabled.contains("list"),
              let grant = try HostFileSelection.grants(r.settings)["source"], grant.resource == r.selector,
              grant.actions.isSubset(of:["read","list"]), grant.actions.contains("read"), grant.pin.name != nil || grant.actions.contains("list") else { throw ComponentAdapterError.denied }
        let local = HostRequest(input:.object([:]),operation:r.operation,execution:r.execution,settings:r.settings,
            action:"read",capability:"file",caller:r.caller,profile:nil,binding:r.binding,device:r.device,
            id:r.id,target:r.target,directory:nil,host:r.host,store:r.store,selector:r.selector,
            localModel:nil,conditional:nil,check:{ try await session.check() },credential:{ throw ComponentAdapterError.denied })
        let scope = try await HostFiles.scope(local)
        let source = try await HostFileVault.shared.resolve(r.input.field("handle"),scope:scope,action:"read")
        guard case .external(let pin) = source.source, pin.root == grant.pin.root, pin.identity == grant.pin.identity,
              grant.pin.name == nil || grant.pin == pin,
              (1...PaperlessAPI.byteLimit).contains(source.size),
              try r.input.field("name").utf8.elementsEqual(source.name.utf8),
              PaperlessAPI.formats[(source.name as NSString).pathExtension.lowercased()] != nil,
              try r.input.field("digest").wholeMatch(of:/[0-9a-f]{64}/) != nil
        else { throw ComponentAdapterError.denied }
        try await HostFiles.check(local,file:source)
        return (local,source)
    }

    static func review(_ request: HostRequest) async throws -> String? {
        guard request.operation["id"] == .string("upload") else { return nil }
        guard let route = routes.first(where:{ $0.operation == "upload" }) else { throw ComponentAdapterError.denied }
        let session = try await route.authorize(request,transport:.init())
        let api = try client(session)
        let file = try await source(session).1
        let digest = try request.input.field("digest")
        let target = try session.endpoint().url().absoluteString
        return "Paperless-ngx · \(target) · #\(api.tag)\n\(file.name.debugDescription) (\(file.size) B, SHA-256 \(digest))"
    }

    static func upload(_ session: ServiceSession, api: PaperlessAPI) async throws -> CJ {
        let (local,source) = try await source(session)
        let bytes = try await HostFiles.read(local,handle:api.input.field("handle"),limit:PaperlessAPI.byteLimit)
        let digest = ComponentAdapterHost.digest(bytes)
        guard bytes.count == source.size, api.input["digest"] == .string(digest) else { throw ComponentAdapterError.conflict }
        let mime = try PaperlessAPI.fileType(bytes,name:source.name)
        // ASCII-only multipart names. Do not transliterate a private filename.
        let name = source.name.wholeMatch(of:/[A-Za-z0-9_-][A-Za-z0-9_. -]{0,127}/) != nil
            ? source.name : "archive-" + String(digest.prefix(16)) + "." + (source.name as NSString).pathExtension.lowercased()
        return try await api.submit(name:String(name),mime:mime,bytes:bytes)
    }
}

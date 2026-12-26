import AidesCore
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

extension ImmichAPI {
    static let originalLimit = 16 << 20

    /// Decode bounded single-frame stills. Render into independent sRGB
    /// pixels to discard metadata, embedded profiles, previews and filenames.
    static func jpeg(_ data: Data, thumbnail: Bool = false) throws -> Data {
        guard !data.isEmpty, data.count <= (thumbnail ? 2 << 20 : originalLimit) else {
            throw ComponentAdapterError.limit
        }
        let types: [UTType] = [.jpeg,.png,.heic,.webP]
        guard let source = CGImageSourceCreateWithData(data as CFData,nil),
              let type = CGImageSourceGetType(source) as String?,
              types.contains(where:{ $0.identifier == type }),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let fields = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [String:Any],
              let width = fields[kCGImagePropertyPixelWidth as String] as? Int,
              let height = fields[kCGImagePropertyPixelHeight as String] as? Int,
              (1...12000).contains(width), (1...12000).contains(height), width * height <= 48_000_000
        else { throw ComponentAdapterError.invalid }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                       kCGImageSourceCreateThumbnailWithTransform:true,
                       kCGImageSourceThumbnailMaxPixelSize:thumbnail ? 640 : 3840] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,options),
              CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
              let space = CGColorSpace(name:CGColorSpace.sRGB),
              let surface = CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,
                 bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ComponentAdapterError.invalid }
        let rect = CGRect(x:0,y:0,width:image.width,height:image.height)
        surface.setFillColor(gray:1,alpha:1)
        surface.fill(rect)
        surface.draw(image,in:rect)
        let result = NSMutableData()
        guard let frame = surface.makeImage(),
              let dest = CGImageDestinationCreateWithData(result,UTType.jpeg.identifier as CFString,1,nil)
        else { throw ComponentAdapterError.failed }
        CGImageDestinationAddImage(dest,frame,[kCGImageDestinationLossyCompressionQuality:0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest), result.length <= (thumbnail ? 2 << 20 : 8 << 20),
              ArtifactFormat.jpeg.accepts(result as Data) else { throw ComponentAdapterError.limit }
        return result as Data
    }

    func fetch(_ input: CJ, major: Int, thumbnail: Bool) async throws -> Data {
        let selected = try resolve(input)
        guard selected.asset.online else { throw ComponentAdapterError.unavailable }
        try await check(selected,major:major)
        let path = ["assets",selected.asset.id,thumbnail ? "thumbnail" : "original"]
        let query: [URLQueryItem] = thumbnail ? [.init(name:"size",value:"thumbnail")] : []
        let result = try await send(.get,path,query:query,limit:thumbnail ? 2 << 20 : Self.originalLimit)
        guard result.status == 200, result.headers["content-type"]?.lowercased().hasPrefix("image/") == true,
              thumbnail || Self.matches(result.body,checksum:selected.asset.checksum)
        else { throw ComponentAdapterError.conflict }
        let copy = try Self.jpeg(result.body,thumbnail:thumbnail)
        try await check(selected,major:major)
        return copy
    }
}

struct ImmichTransfer: Sendable {
    let session: ServiceSession
    let api: ImmichAPI
    var input: CJ { session.request.input }

    func local(_ args: CJ = .object([:])) throws -> HostRequest {
        let r = session.request
        guard r.caller == "view", ["upload","download"].contains(session.route.operation),
              r.action == "create", r.localModel == nil, r.mailBasis == nil, r.conditional == nil,
              r.settings["operations"]?.strings.contains("list") == true,
              r.input["resource"] == .string(api.resource) else { throw ComponentAdapterError.denied }
        try EcoE07.requirePurpose(r.purposeGrant,route:session.route)
        return HostRequest(input:args,operation:r.operation,execution:r.execution,settings:r.settings,
            action:session.route.operation == "upload" ? "read" : "create",capability:"file",caller:r.caller,
            profile:nil,binding:r.binding,device:r.device,id:r.id,target:r.target,directory:nil,host:r.host,
            store:r.store,selector:r.selector,localModel:nil,conditional:nil,check:{
                try await session.check()
                try EcoE07.requirePurpose(r.purposeGrant,route:session.route)
            },credential:{ throw ComponentAdapterError.denied })
    }

    func source() async throws -> HostFile {
        let request = try local()
        let scope = try await HostFiles.scope(request)
        let file = try await HostFileVault.shared.resolve(input.field("handle"),scope:scope,action:"read")
        guard session.route.operation == "upload", request.settings["operations"]?.strings.contains("read") == true,
              case .external(let pin) = file.source, pin.name != nil,
              let grant = try HostFileSelection.grants(request.settings)["source"],
              grant.actions.contains("read"), grant.actions.isSubset(of:["read","list"]),
              grant.binding == request.binding.id, grant.resource == api.resource, grant.target == request.target,
              grant.pin.root == pin.root, grant.pin.identity == pin.identity, grant.pin.name == nil || grant.pin == pin,
              (1...ImmichAPI.originalLimit).contains(file.size),
              ["jpg","jpeg","png","webp","heic"].contains((file.name as NSString).pathExtension.lowercased()),
              try input.field("name").utf8.elementsEqual(file.name.utf8),
              try input.field("digest").wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw ComponentAdapterError.denied }
        try await HostFiles.check(request,file:file)
        return file
    }

    func upload(major: Int) async throws -> CJ {
        let file = try await source()
        let data = try await HostFiles.read(local(),handle:input.field("handle"),limit:ImmichAPI.originalLimit)
        guard file.size == data.count, input["digest"] == .string(ComponentAdapterHost.digest(data))
        else { throw ComponentAdapterError.conflict }
        let jpeg = try ImmichAPI.jpeg(data)
        _ = try await source()
        return try await api.submit(jpeg,major:major)
    }

    func destination() async throws -> ComponentFilePin {
        let request = try local()
        let scope = try await HostFiles.scope(request)
        let directory = try input.field("directory"), name = try ImmichAPI.newName(input)
        try ComponentFilePin.validate(name)
        let file = try await HostFileVault.shared.resolve(directory,scope:scope,action:"create")
        guard session.route.operation == "download", name.lowercased().hasSuffix(".jpg"), !name.hasPrefix("."),
              case .external(let pin) = file.source, pin.name == nil,
              let grant = try HostFileSelection.grants(request.settings)["output"], grant.pin == pin,
              grant.resource == api.resource, grant.actions == ["create"], grant.binding == request.binding.id,
              grant.target == request.target else { throw ComponentAdapterError.denied }
        try await HostFiles.withTarget(request,handle:directory,action:"create") { fd,_ in
            try FileSaveDisk.vacant(name,in:fd)
        }
        return pin
    }

    func download(major: Int) async throws -> CJ {
        _ = try await destination()
        let bytes = try await api.fetch(input,major:major,thumbnail:false)
        _ = try await destination()
        let name = try input.field("name")
        let scope = try await HostFiles.scope(local())
        let handle = try await HostFileVault.shared.issue(HostFile.stage(bytes,name:name),scope:scope)
        do {
            let args = try CJ.object(["directory":.string(input.field("directory")),
                                       "name":.string(name),"handle":.string(handle)])
            let saved = try await FileSaveHost.execute(local(args))
            await HostFileVault.shared.revoke(handle)
            return saved
        } catch {
            await HostFileVault.shared.revoke(handle)
            throw error
        }
    }

    func preview(major: Int) async throws -> CJ {
        let r = session.request
        let receipt = await r.store.snapshot().components.receipts[r.id]
        guard receipt?["status"] == .string("dispatching"), receipt?["binding"] == .id(r.binding.id),
              receipt?["operation"] == .string("preview"), receipt?["device"] == .id(r.device),
              r.operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
        else { throw ComponentAdapterError.denied }
        let bytes = try await api.fetch(input,major:major,thumbnail:true)
        let preview = try await FilePreviewHost.project(name:"photo.jpg",page:1,token:"inline",
                                                       check:{ try await session.check() }) { maximum in
            guard bytes.count <= maximum else { throw ComponentAdapterError.limit }
            return bytes
        }
        return .object(["name":.string("photo.jpg"),"kind":.string("staged"),"size":.int(bytes.count),
                        "mediaType":.string("image/jpeg"),"preview":preview])
    }
}

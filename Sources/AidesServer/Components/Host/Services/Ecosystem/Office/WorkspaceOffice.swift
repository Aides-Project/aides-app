import AidesCore
import Foundation

/// Fixed destinations for a human's three separate Picker authorizations.
/// No arbitrary path, MIME type, secondary Drive credential or MCP fallback.
struct WorkspaceOffice: Sendable {
    let product: GoogleOfficeFile
    let origin, collection, title, format, mime, mainPart: String
    static let limit = 10_000_000
    static let fields = "id,mimeType,trashed,isAppAuthorized,version,capabilities(canEdit,canModifyContent,canDownload)"

    init(profile: String) throws {
        guard let file = GoogleOfficeFile(rawValue:profile) else { throw ComponentAdapterError.denied }
        product = file
        switch file {
        case .docs:
            origin = "https://docs.googleapis.com"
            collection = "/v1/documents"
            title = "Docs"
            format = "docx"
            mainPart = "word/document.xml"
        case .sheets:
            origin = "https://sheets.googleapis.com"
            collection = "/v4/spreadsheets"
            title = "Sheets"
            format = "xlsx"
            mainPart = "xl/workbook.xml"
        case .slides:
            origin = "https://slides.googleapis.com"
            collection = "/v1/presentations"
            title = "Slides"
            format = "pptx"
            mainPart = "ppt/presentation.xml"
        default: throw ComponentAdapterError.denied
        }
        guard let type = GoogleDriveItem.formats[format] else { throw ComponentAdapterError.invalid }
        mime = type
    }

    init(_ session: ServiceSession, id: String) throws {
        let route = session.route, request = session.request, account = try session.principal()
        try self.init(profile:route.profile)
        guard GoogleOfficeFile.valid(id), request.selector == id,
              request.settings["resources"] == .array([.string(id)]),
              request.settings["connection"]?.uuid == account.id,
              request.settings["operations"]?.strings.contains(route.operation) == true,
              request.input["resource"] == nil || request.input["resource"] == .string(id),
              request.operation["id"] == .string(route.operation),
              request.operation["availability"] == .array([.string("view")]),
              request.operation["connection"] == .string(route.profile),
              request.profile == route.profile, request.binding.entry == route.profile,
              request.binding.component == account.installation.uuidString,
              request.action == route.action, request.capability == "service",
              request.caller == "view", request.localModel == nil, request.mailBasis == nil,
              let grant = request.purposeGrant, grant.expiresAt > .now, grant.allowed.contains(.display),
              route.requiresResource, route.callers == ["view"], route.scopes == ["file"],
              route.methods == ["oauth"], route.origin == origin, case .official(let base) = route.endpoint,
              [origin,origin + collection,origin + String(collection.prefix(3))].contains(base),
              try session.endpoint().url().absoluteString == base,
              account.entry == route.profile, account.declaration == route.profile,
              account.origin == origin, account.method == "oauth", account.scopes == ["file"],
              !account.expired, account.endpoint == nil, !account.privateNetwork
        else { throw ComponentAdapterError.denied }
    }

    func drive(id: String, exporting: Bool) throws -> (ServiceEndpoint, URL) {
        guard GoogleOfficeFile.valid(id) else { throw ComponentAdapterError.denied }
        let target = try ServiceEndpoint(official:"https://www.googleapis.com/drive/v3/files")
        let query = exporting ? [URLQueryItem(name:"mimeType",value:mime)] :
            [URLQueryItem(name:"fields",value:Self.fields), .init(name:"supportsAllDrives",value:"true")]
        return try (target, target.url(segments:exporting ? [id,"export"] : [id],query:query))
    }

    func batch(id: String, target: ServiceEndpoint) throws -> URL {
        guard GoogleOfficeFile.valid(id) else { throw ComponentAdapterError.denied }
        return try target.validate(origin + collection + "/" + id + ":batchUpdate")
    }

    func version(_ response: ServiceResponse, id: String, editing: Bool, downloading: Bool) throws -> String {
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let file = try? ComponentJSONDocument.decode(response.body,path:"workspace.file"),
              file["id"] == .string(id), file["mimeType"] == .string(product.mime),
              file["trashed"] == .bool(false), file["isAppAuthorized"] == .bool(true),
              file["shortcutDetails"] == nil, file["error"] == nil,
              let version = file["version"]?.stringValue, let number = Int64(version),
              number > 0, String(number) == version,
              let rights = file["capabilities"], let editable = rights["canEdit"]?.boolValue,
              let writable = rights["canModifyContent"]?.boolValue,
              let downloadable = rights["canDownload"]?.boolValue,
              !editing || editable && writable, !downloading || downloadable
        else { throw ComponentAdapterError.denied }
        return version
    }

    static func approved(_ request: HostRequest) async throws {
        let state = await request.store.snapshot()
        guard let row = state.components.receipts[request.id],
              row["source"] == .string("view"), row["serviceView"] == .bool(true),
              row["chatGesture"] == nil, row["approver"]?.uuid != nil, row["pageGrant"] != nil,
              row["status"] == .string("dispatching"), row["device"]?.uuid == request.device,
              row["binding"]?.uuid == request.binding.id, row["generation"]?.uuid == request.binding.generation,
              row["version"]?.intValue == request.binding.version, row["operation"] == request.operation["id"]
        else { throw ComponentAdapterError.denied }
        try await request.check()
    }
}

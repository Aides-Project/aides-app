import AidesCore
import Foundation

enum DriveMCPError: Error { case restricted }

/// The only Drive operations that can cross the MCP boundary. Tool names,
/// search syntax, fields and page size are chosen here, never by a manifest.
enum DriveMCPCommand: Sendable {
    case search(String, token: String?)
    case metadata(DriveMCPFile)
    case read(DriveMCPFile)

    var name: String {
        switch self {
        case .search: "search_files"
        case .metadata: "get_file_metadata"
        case .read: "read_file_content"
        }
    }

    static func keyword(_ raw: String) throws -> String {
        let value = try GmailMCPScreen.text(raw, limit: 255)
        let normalized = value.precomposedStringWithCompatibilityMapping
        guard !value.isEmpty, value.count <= 255, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              normalized.range(of: #"['\\]"#, options: .regularExpression) == nil,
              normalized.rangeOfCharacter(from: .alphanumerics) != nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    func arguments(for route: ServiceRoute) throws -> CJ {
        let denied = ComponentAdapterError.denied
        let purpose = GoogleDrivePurpose.agent
        guard route.profile == purpose.rawValue, route.origin == purpose.origin,
              case .specialized = route.endpoint, route.methods == ["oauth"], route.callers == ["agent"],
              route.action == "read", purpose.permits(route.scopes), route.optionalScopes.isEmpty,
              route.operation != "extract" || route.scopes.contains("drive.read") else { throw denied }
        switch self {
        case .search(let keyword, let token):
            guard route.operation == "find" else { throw denied }
            var args: [String:CJ] = [
                "query": .string("title contains '" + (try Self.keyword(keyword)) + "' and trashed = false"),
                "pageSize": .int(5), "excludeContentSnippets": .bool(true)
            ]
            if let token { args["pageToken"] = .string(token) }
            return .object(args)
        case .metadata(let file):
            guard ["details","extract"].contains(route.operation) else { throw denied }
            return .object(["fileId": .string(file.id), "excludeContentSnippets": .bool(true)])
        case .read(let file):
            guard route.operation == "extract", file.readable else { throw denied }
            return .object(["fileId": .string(file.id), "includeComments": .bool(false)])
        }
    }

    enum Result: Sendable {
        case page([DriveMCPFile], next: String?, filtered: Bool)
        case metadata
        case excerpt(String)
    }

    func project(_ value: CJ) throws -> Result {
        let invalid = ComponentAdapterError.invalid
        guard value.objectValue != nil else { throw invalid }
        switch self {
        case .search(let keyword, _):
            guard let fields = value.objectValue, Set(fields.keys).isSubset(of:["files","nextPageToken"]),
                  let rows = (value["files"] ?? .array([])).arrayValue, rows.count <= 5 else { throw invalid }
            let next = value["nextPageToken"]?.stringValue
            if value["nextPageToken"] != nil {
                guard let next, (1...4096).contains(next.utf8.count),
                      next.utf8.allSatisfy({ (33...126).contains($0) }) else { throw invalid }
            }
            var seen = Set<String>()
            let files = try rows.compactMap { row -> DriveMCPFile? in
                guard let file = try DriveMCPFile(row),
                      file.title.range(of:keyword, options:[.caseInsensitive,.diacriticInsensitive]) != nil else { return nil }
                guard seen.insert(file.id).inserted else { throw invalid }
                return file
            }
            return .page(files, next:next, filtered:files.count != rows.count)
        case .metadata(let expected):
            guard let current = try DriveMCPFile(value), current == expected else { throw ComponentAdapterError.conflict }
            return .metadata
        case .read(let file):
            guard file.readable, DriveMCPFile.permitted(value), value["title"] == .string(file.title),
                  value["id"] == nil || value["id"] == .string(file.id),
                  value["etag"] == nil || value["etag"] == .string(file.etag),
                  value["mimeType"] == nil || value["mimeType"] == .string(file.mime),
                  value["sharedDriveId"] == file.sharedDrive.map(CJ.string),
                  value["parentId"] == nil || value["parentId"] == file.parent.map(CJ.string),
                  value["fileId"] == nil || value["fileId"] == .string(file.id),
                  value["commentThreads"] == nil || value["commentThreads"] == .array([]),
                  value["textFormattingNotSupported"] == nil || value["textFormattingNotSupported"] == .bool(false),
                  let body = value["fileContent"]?.stringValue, !body.isEmpty
            else { throw ComponentAdapterError.denied }
            // Google supplies a possibly incomplete representation, not the original document.
            var bytes = body.utf8.prefix(4096)
            while String(bytes:bytes, encoding:.utf8) == nil { bytes = bytes.dropLast() }
            let excerpt = try GmailMCPScreen.text(String(decoding:bytes, as:UTF8.self), limit:4096, multiline:true)
            return .excerpt(excerpt)
        }
    }
}

/// Google independently filters against ACL, IRM/DLP, CAA, CSE and abuse
/// status on every call. Never follow a shortcut or bridge an omitted result
/// using human REST credentials. Also enforce explicit restrictions locally.
struct DriveMCPFile: Equatable, Sendable {
    let id: String
    let title: String
    let etag: String
    let mime: String
    let sharedDrive: String?
    // Include location in the pre- and post-read metadata comparisons. A move
    // inside the same shared drive invalidates the task-local file reference.
    let parent: String?

    private static func identifier(_ value: String) -> Bool {
        value.lowercased() != "root" && value.wholeMatch(of:/[A-Za-z0-9_-]{1,256}/) != nil
    }

    var folder: Bool { mime == "application/vnd.google-apps.folder" }
    var readable: Bool {
        // A Drive for desktop pointer is metadata, even when labelled as plain text.
        guard !GoogleDriveItem.desktopReference(title) else { return false }
        return mime.hasPrefix("text/") || mime.hasPrefix("video/") || [
            "application/vnd.google-apps.document", "application/vnd.google-apps.presentation",
            "application/vnd.google-apps.spreadsheet", "application/pdf", "application/msword",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            "application/vnd.oasis.opendocument.spreadsheet", "application/vnd.oasis.opendocument.presentation",
            "application/vnd.oasis.opendocument.text", "image/png", "image/jpeg", "image/jpg"
        ].contains(mime)
    }

    init?(_ row: CJ) throws {
        guard let id = row["id"]?.stringValue, Self.identifier(id),
              let title = row["title"]?.stringValue, !title.isEmpty,
              let mime = row["mimeType"]?.stringValue, mime.wholeMatch(of:/[A-Za-z0-9.+_-]{1,64}\/[A-Za-z0-9.+_-]{1,128}/) != nil,
              let etag = row["etag"]?.stringValue, (1...512).contains(etag.utf8.count)
        else { throw ComponentAdapterError.invalid }
        let sharedDrive = row["sharedDriveId"]?.stringValue
        let parent = row["parentId"]?.stringValue
        guard row["sharedDriveId"] == nil || sharedDrive.map(Self.identifier) == true,
              row["parentId"] == nil || parent.map(Self.identifier) == true, parent != id
        else { throw ComponentAdapterError.invalid }
        guard GoogleDriveItem.supportedType(mime) else { return nil }
        guard Self.permitted(row) else { return nil }
        self.id = id
        self.title = try GmailMCPScreen.text(title, limit:512)
        self.etag = etag
        self.mime = mime
        self.sharedDrive = sharedDrive
        self.parent = parent
    }

    /// A read response may narrow visibility after metadata was checked.
    static func permitted(_ row: CJ) -> Bool {
        guard row["trashed"] == nil || row["trashed"] == .bool(false),
              row["isAppAuthorized"] == nil || row["isAppAuthorized"] == .bool(true),
              row["shortcutDetails"] == nil,
              row["downloadRestriction"]?.objectValue?.values.allSatisfy({ $0 == .bool(false) })
                ?? (row["downloadRestriction"] == nil),
              row["capabilities"] == nil || row["capabilities"]?.objectValue != nil,
              row["capabilities"]?["canDownload"] == nil || row["capabilities"]?["canDownload"] == .bool(true)
        else { return false }
        return true
    }
}

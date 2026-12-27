import AidesCore
import Foundation

/// A file's identity is its provider ID, never its path or display name. Only
/// the host sees parent IDs, provider versions, checksums and export links.
struct GoogleDriveItem: Sendable {
    static let folder = "application/vnd.google-apps.folder"
    static let formats = [
        "pdf":"application/pdf",
        "docx":"application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx":"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx":"application/vnd.openxmlformats-officedocument.presentationml.presentation"
    ]
    static let fields = "id,name,mimeType,parents,driveId,version,modifiedTime,trashed,isAppAuthorized," +
        "size,sha256Checksum,capabilities(canDownload,canAddChildren,canListChildren),exportLinks"

    let id, name, mime, modified, version: String
    let parent, drive, checksum: String?
    let size: Int?
    let canAdd, canList: Bool
    let formats: [String]
    var directory: Bool { mime == Self.folder }

    static func valid(_ id: String) -> Bool {
        id.lowercased() != "root" && id.wholeMatch(of:/[A-Za-z0-9_-]{1,200}/) != nil
    }

    /// A malformed Google type must not be read as an ordinary blob.
    static func supportedType(_ value: String) -> Bool {
        guard value.utf8.count <= 256,
              value.wholeMatch(of:#/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/#) != nil
        else { return false }
        let normalized = value.lowercased()
        guard normalized.hasPrefix("application/vnd.google-apps.") else { return true }
        return normalized == value &&
            !["application/vnd.google-apps.shortcut","application/vnd.google-apps.drive-sdk"].contains(normalized)
    }

    static func leaf(_ name: String) throws -> String {
        guard ResolvedLocationItem.leaf(name), !name.hasSuffix("."),
              name == name.trimmingCharacters(in:.whitespacesAndNewlines),
              !name.contains(":") else { throw ComponentAdapterError.invalid }
        return name
    }

    init(_ value: CJ, scope: String) throws {
        id = try value.field("id")
        name = try Self.leaf(value.field("name"))
        mime = try value.field("mimeType")
        modified = try value.field("modifiedTime")
        drive = value["driveId"]?.stringValue
        let parents = value["parents"]?.strings ?? []
        parent = parents.first
        let revision = try value.field("version")
        guard Self.valid(id), value["trashed"] == .bool(false), value["isAppAuthorized"] == .bool(true),
              Self.supportedType(mime),
              value["shortcutDetails"] == nil, value["driveId"] == nil || drive.map(Self.valid) == true,
              value["parents"] == nil || value["parents"]?.arrayValue == parents.map(CJ.string),
              parents.count <= 1, parents.allSatisfy(Self.valid), parent != id,
              revision.wholeMatch(of:/[0-9]{1,20}/) != nil,
              (try? Date(modified,strategy:.iso8601)) != nil ||
                (try? Date(modified,strategy:.iso8601.time(includingFractionalSeconds:true))) != nil
        else { throw ComponentAdapterError.denied }
        let permissions = value["capabilities"]
        canAdd = mime == Self.folder && permissions?["canAddChildren"] == .bool(true)
        canList = mime == Self.folder && permissions?["canListChildren"] == .bool(true)
        let download = permissions?["canDownload"] == .bool(true)
        let permitted: [String] = switch mime {
        case "application/vnd.google-apps.document": ["pdf","docx"]
        case "application/vnd.google-apps.spreadsheet": ["pdf","xlsx"]
        case "application/vnd.google-apps.presentation": ["pdf","pptx"]
        case "application/vnd.google-apps.drawing": ["pdf"]
        default: []
        }
        formats = permitted.filter { format in
            guard download, let key = Self.formats[format], let link = value["exportLinks"]?[key]?.stringValue else {
                return false
            }
            // Presence is a capability hint. Never follow this URL.
            return !link.isEmpty
        }
        let link = Self.desktopReference(name)
        if download, !mime.hasPrefix("application/vnd.google-apps."), !link,
           let length = value["size"]?.stringValue.flatMap(Int.init), length >= 0 {
            size = length
            checksum = value["sha256Checksum"]?.stringValue
            if value["sha256Checksum"] != nil, checksum?.wholeMatch(of:/[0-9a-f]{64}/) == nil {
                throw ComponentAdapterError.invalid
            }
        } else {
            size = nil
            checksum = nil
        }
        version = try TaskBasis.fingerprint([scope,drive ?? "",parent ?? "",id,revision,mime,name,modified,
            String(size ?? -1),checksum ?? "",String(canAdd),String(canList),formats.joined(separator:",")])
    }

    static func desktopReference(_ name: String) -> Bool {
        ["gdoc","gsheet","gslides","gdraw","gform","gmap","gsite","gshortcut"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    var choice: CJ {
        var result: [String:CJ] = ["id":.string(id),"title":.string(name),"type":.string(directory ? "folder":"file")]
        result["driveID"] = drive.map(CJ.string)
        return .object(result)
    }

    func row(folder: String) -> CJ {
        var result: [String:CJ] = [
            "id":.string(id),"title":.string(name),"type":.string(directory ? "folder":"file"),
            "version":.string(version),"modified":.string(modified),"mimeType":.string(mime),
            "detail":.string(ServiceRowText.fileDetails(modified, bytes: size)),
            "path":.string(folder.isEmpty ? id : folder + "/" + id),
            "downloadable":.bool(size != nil),"exportFormats":.array(formats.map(CJ.string))
        ]
        result["size"] = size.map(CJ.int)
        return .object(result)
    }
}

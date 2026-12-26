import AidesCore
import Foundation

extension ComponentClient {
    func canPreviewImmich(_ op: ComponentJSON, page: ComponentJSON) -> Bool {
        guard page.text("entry") == "immich", op.fieldID == "preview",
              let access: ServiceDocumentAccess = serviceDocuments(page), access.service == "immich", access.allowed.contains("preview"),
              op == nativeHostOperation(.object(["operation":.string("preview")]),page:page) else { return false }
        return true
    }
}

extension ServiceDocumentAccess {
    func immichNotice(on page: ComponentJSON) -> String? {
        guard allowed.contains("browse") else {
            return L10n.text("Select an Immich account and album in Area Settings. Allow browsing and display.")
        }
        if page.text("entry") == "transfer", !allowed.contains("list") {
            return L10n.text("Choose an upload source or a download folder in Area Settings. Allow listing and the matching transfer actions.")
        }
        return nil
    }

    private static func supportedPhoto(_ row: ComponentJSON) -> Bool {
        row.text("kind") == "external" && (1...(16 << 20)).contains(row["size"]?.intValue ?? 0) &&
            row.text("handle").wholeMatch(of: /[a-f0-9]{64}/) != nil &&
            ["jpg","jpeg","png","webp","heic"].contains((row.text("name") as NSString).pathExtension.lowercased())
    }

    /// H1 returns source rows and an output handle together. Narrow the
    /// response before any expressions in the component can read it.
    func projection(_ value: ComponentJSON, source: String) -> ComponentJSON {
        guard service == "immich" else { return value }
        guard allowed.contains(source) else { return .null }
        if source == "browse" { return value["resource"] == .string(resource) ? value : .null }
        guard source == "list" else { return .null }
        let list = allowed.contains("upload") ?
            value.updating("items",.array(value.items("items").filter(Self.supportedPhoto))) :
            .object(["items":.array([])])
        return list.updating("directory",allowed.contains("download") ? value["directory"] : nil)
    }

    func allowsImmichRow(_ operation: String, row: ComponentJSON) -> Bool {
        guard service == "immich" else { return true }
        switch operation {
        case "preview","download": return row.flag("online")
        case "add": return row.flag("editable") && row.flag("addable")
        case "remove": return row.flag("editable")
        case "upload","read": return Self.supportedPhoto(row)
        case "create": return row == .null
        default: return false
        }
    }

    func validateImmich(_ operation: String, input: ComponentJSON, row: ComponentJSON,
                        data: [String:ComponentJSON], fields: ComponentJSON) throws {
        let invalid = ComponentPage.Invalid.missingValue
        guard let listing = data["browse"], listing["resource"] == .string(resource),
              allowsImmichRow(operation,row:row) else { throw invalid }
        if operation == "read" { return } // Shared H1 validation pins the handle.
        guard input["resource"] == .string(resource) else { throw invalid }
        if operation == "upload" {
            guard input.objectValue?.count == 4 else { throw invalid }
            return // Shared H1 validation pins the reviewed file and digest.
        }
        if operation == "create" || operation == "download" {
            let name = input.text("name")
            guard (1...96).contains(name.utf8.count), name == name.trimmed,
                  name.rangeOfCharacter(from:.controlCharacters) == nil, !name.contains(where: \.isNewline),
                  !name.unicodeScalars.contains(where:{ $0.properties.isBidiControl }),
                  name.utf8.elementsEqual(fields.text(operation == "create" ? "albumName" : "name").utf8)
            else { throw invalid }
            if operation == "create" {
                guard input.objectValue?.count == 2 else { throw invalid }
                return
            }
            guard !name.hasPrefix("."), name.lowercased().hasSuffix(".jpg"),
                  (try? ComponentFilePin.validate(name)) != nil,
                  input.text("directory").wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  input["directory"] == data["list"]?["directory"] else { throw invalid }
        }
        guard input.objectValue?.count == (operation == "download" ? 5 : 3),
              listing.items("items").contains(row), ImmichSelection.uuid(row.fieldID),
              (1...3072).contains(row.text("version").utf8.count),
              input["id"] == row["id"], input["version"] == row["version"] else { throw invalid }
        if operation == "add" || operation == "remove" {
            guard listing.flag("editable"), operation != "add" || !listing.text("destination").isEmpty else { throw invalid }
        }
    }
}

import AidesCore
import SwiftUI

/// Only navigate within the last checked, single-level listing. Never infer
/// children from filenames, links or a result belonging to a previous folder.
struct ComponentStorageFolders: Equatable {
    struct Child: Equatable {
        let name: String
        let path: String
    }
    let source: String
    let field: String
    let offset: String?
    let current: String
    let children: [Child]
    let partial: Bool

    func title(for child: Child) -> String {
        guard children.contains(where: {
            $0.path != child.path && $0.name.caseInsensitiveCompare(child.name) == .orderedSame
        }) else { return child.name }
        return child.name + " [" + String(child.path.split(separator: "/").last ?? "") + "]"
    }

    var parent: String? {
        current.isEmpty ? nil : current.components(separatedBy:"/").dropLast().joined(separator:"/")
    }

    init?(storage: ComponentStorageContext, source: ComponentJSON, fields: ComponentJSON, result: ComponentJSON?) {
        let drive = storage.profile != .webdav
        let argument = drive ? "folder" : "path"
        func stateKey(_ key: String) -> String? {
            guard let expression = source["input"]?[key]?.stringValue, expression.hasPrefix("$state."),
                  expression.components(separatedBy:".").count == 2 else { return nil }
            return String(expression.dropFirst(7))
        }
        guard source.text("operation") == "browse", let key = stateKey(argument),
              let current = fields[key]?.stringValue, let result,
              ["ok","empty","partial"].contains(result.text("status")),
              result[argument]?.stringValue?.utf8.elementsEqual(current.utf8) == true,
              !drive || result["resource"] == storage.binding.items("resources").first else { return nil }
        func safe(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("\\") &&
                name.rangeOfCharacter(from:.controlCharacters) == nil &&
                !name.unicodeScalars.contains { $0.properties.isBidiControl }
        }
        let parts = current.isEmpty ? [] : current.components(separatedBy:"/")
        guard parts.allSatisfy(safe) else { return nil }
        let dropbox = storage.profile == .dropbox
        if dropbox && (parts.count > 5 || !parts.allSatisfy({ $0.wholeMatch(of:/id:[A-Za-z0-9_-]{1,128}/) != nil })) {
            return nil
        }
        self.partial = result.text("status") == "partial"
        self.source = source.fieldID
        self.field = key
        self.current = current
        self.offset = stateKey("offset")
        var seen = Set<String>()
        self.children = result.items("items").prefix(500).compactMap { row in
            let name = row.text(drive ? "title" : "name")
            let path = row.text("path")
            let steps = path.components(separatedBy:"/")
            guard row.text(drive ? "type" : "kind") == "folder", safe(name),
                  storage.nextcloud == nil || row["code"]?.intValue == 200,
                  steps.count == parts.count + 1, let leaf = steps.last, safe(leaf),
                  path.utf8.elementsEqual(((current.isEmpty ? "" : current + "/") + row.text(drive ? "id" : "name")).utf8),
                  !dropbox || (parts.count < 5 && leaf.wholeMatch(of:/id:[A-Za-z0-9_-]{1,128}/) != nil),
                  seen.insert(path).inserted else { return nil }
            return Child(name:name,path:path)
        }
    }

    func moving(to path: String, fields: ComponentJSON) -> ComponentJSON? {
        guard fields[field]?.stringValue?.utf8.elementsEqual(current.utf8) == true,
              parent?.utf8.elementsEqual(path.utf8) == true || children.contains(where:{ $0.path.utf8.elementsEqual(path.utf8) })
        else { return nil }
        return resetSelection(in:fields.updating(field,.string(path)))
    }

    func resetSelection(in fields: ComponentJSON) -> ComponentJSON {
        var next = fields
        if let offset, fields[offset]?.intValue != nil { next = next.updating(offset,.number(0)) }
        // A manually selected WebDAV item and ETag belong to the old directory.
        if field == "path" {
            for key in ["item","etag"] where fields[key]?.stringValue != nil {
                next = next.updating(key,.string(""))
            }
        }
        if fields["replaceid"] != nil && fields["replaceversion"] != nil {
            next = next.updating("replaceid",.string("")).updating("replaceversion",.string(""))
        }
        return next
    }
}

extension ComponentClient {
    func storageFolders(_ storage: ComponentStorageContext, page: ComponentPage, binding: ComponentJSON,
                        fields: ComponentJSON, data: [String:ComponentJSON]) -> ComponentStorageFolders? {
        guard let source = page.sources.first(where:{ $0.text("operation") == "browse" }),
              storageRead(source,page:binding) else { return nil }
        return ComponentStorageFolders(storage:storage,source:source,fields:fields,result:data[source.fieldID])
    }
}

struct ComponentStorageToolbar: View {
    let storage: ComponentStorageContext
    let folders: ComponentStorageFolders?
    var accountLabel: String? = nil
    var hostLabel: String? = nil
    let move: (String) -> Void

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            SettingsDetail(storage.nextcloud == nil ? storage.profile.title : "Nextcloud",
                           value: accountLabel ?? storage.account.fieldName)
            if let folders {
                SettingsDetail(L10n.text("Folder"), value: currentFolder(folders))
                SettingsActions {
                    if let parent = folders.parent {
                        Button { move(parent) } label: {
                            Label(L10n.text("Up one level"), systemImage: "arrow.up")
                        }
                    }
                    if !folders.children.isEmpty {
                        DesktopActionMenu(L10n.text("Open folder…")) {
                            ForEach(folders.children, id: \.path) { item in
                                Button { move(item.path) } label: { Text(verbatim: folders.title(for: item)) }
                            }
                        }
                    }
                }
                if folders.partial {
                    Text(FileLocationStatus.partial.locationNotice).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
            if let files = storage.nextcloud, !files.allowed.contains("save") {
                Text(ccText("To save a copy, allow downloads and storage, then choose an output folder and enable file listing and saving.",
                            "如需另存副本，请允许下载和存储，选择输出文件夹，并启用文件列表与保存。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else if let output = storage.binding["fileSelections"]?["output"]?["name"]?.stringValue {
                SettingsDetail(L10n.text("Download folder"), value: output)
                if let hostLabel { SettingsDetail(L10n.text("Destination"), value: hostLabel) }
            }
            if !Set(storage.binding.strings("operations")).isDisjoint(with:["upload","replace"]) {
                Text(storage.profile != .webdav && storage.profile != .dropbox ? L10n.text("Uploads create new files only. A name conflict stops the upload.") :
                        L10n.text("New uploads stop on conflict. Replacing a file requires its current version and approval."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            DisclosureGroup(L10n.text("Technical details")) {
                SettingsDetail(ccText("Connection ID", "连接编号"), value: storage.account.fieldID)
                if storage.profile != .webdav || storage.nextcloud != nil {
                    SettingsDetail(ccText("Resource identifier", "资源标识"),
                                   value: storage.binding.strings("resources").joined(separator: "\n"))
                }
                if let folders, storage.profile != .webdav, !folders.current.isEmpty {
                    SettingsDetail(ccText("Folder IDs", "文件夹编号"), value: folders.current)
                }
            }
        }.fixedSize(horizontal:false,vertical:true)
    }

    private func currentFolder(_ folders: ComponentStorageFolders) -> String {
        if storage.profile == .webdav {
            let root = storage.nextcloud == nil ? "" : storage.binding.strings("resources").first ?? ""
            if folders.current.isEmpty { return root.isEmpty ? ccText("Authorized root", "已授权的根目录") : root }
            return (root == "/" || root.isEmpty ? "" : root + "/") + folders.current
        }
        guard let id = folders.current.split(separator: "/").last else {
            return ccText("Authorized root", "已授权的根目录")
        }
        // These providers return IDs for the currently displayed path.
        // A child's label from an older listing is not its verified name.
        return ccText("Folder ID \(id)", "文件夹编号 \(id)")
    }
}

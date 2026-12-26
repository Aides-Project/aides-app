import AidesCore
import Foundation

struct ComponentStorageContext: Equatable {
    let profile: ComponentStorageProfile
    let account: ComponentJSON
    let binding: ComponentJSON
    var nextcloud: NextcloudFilePage? = nil

    /// The selected row is transient. Do not preview a folder, a failed
    /// multistatus item or a result left over from another directory.
    func canPreviewWebDAV(_ row: ComponentJSON, listing: ComponentJSON?, fields: ComponentJSON) -> Bool {
        if let nextcloud { return nextcloud.permits("previewfile",row:row,listing:listing,fields:fields) }
        guard profile == .webdav, binding.strings("operations").contains("previewfile"),
              account.strings("scopes").contains("dav.read"),
              let listing, ["ok","partial"].contains(listing.text("status")),
              let folder = listing["path"]?.stringValue,
              folder.utf8.elementsEqual(fields.text("path").utf8), listing.items("items").contains(row),
              row.text("kind") == "file", row["code"]?.intValue == 200 else { return false }
        let name = row.text("name")
        return row.text("path").utf8.elementsEqual((folder.isEmpty ? name : folder + "/" + name).utf8)
            && WebDAVPreviewSupport.permits(name:name,size:row["size"]?.intValue,tag:row.text("etag"))
    }

    func accepts(_ operation: ComponentJSON) -> Bool {
        if let nextcloud { return nextcloud.allowed.contains(operation.fieldID) }
        return binding.strings("operations").contains(operation.fieldID) &&
            operation.strings("availability").contains("view") &&
            profile.permitted([operation],account:account).contains(operation.fieldID)
    }
}

extension ComponentClient {
    func storageContext(_ page: ComponentJSON) -> ComponentStorageContext? {
        guard page.text("kind") == "view", page.flag("enabled"), bindings.contains(page),
              !pagePresentation(page).needsReview,
              let connector = bindings.first(where:{ $0["id"] == page["connector"] }),
              let account = connections.first(where:{
                  $0["id"] == connector["connection"] && $0["entry"] == connector["entry"] &&
                      $0["installation"] == connector["installation"]
              }) else { return nil }
        if connector.text("entry") == "nextcloud" {
            guard page.text("entry") == "nextcloud",
                  let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
                  let files = NextcloudFilePage(package:package,binding:connector,account:account) else { return nil }
            return ComponentStorageContext(profile:.webdav,account:account,binding:connector,nextcloud:files)
        }
        guard let profile = ComponentStorageProfile.account(account),
              profile.acceptsResources(connector.strings("resources")) else { return nil }
        return ComponentStorageContext(profile:profile,account:account,binding:connector)
    }

    private func permitsBitmap(_ route: ServiceBitmapPreview, operation op: ComponentJSON,
                               action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let binding = bindings.first(where:{ $0["id"] == page["connector"] }),
              route.permits(op,connector:binding.text("entry"),view:page.text("entry"),source:action["id"]),
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              package["manifest"]?.fieldID == route.component, !package.flag("invalid"), !package.flag("incompatible")
        else { return false }
        switch route {
        case .immich: return canPreviewImmich(op,page:page)
        case .slides:
            guard let id = binding.items("resources").first?.stringValue, GoogleOfficeFile.valid(id),
                  binding.items("resources").count == 1,
                  let account = connections.first(where:{ $0["id"] == binding["connection"] }),
                  let service = ServiceResourceSelection(connector:package["connectors"]?[route.rawValue],
                      entry:route.rawValue,installation:package.fieldID),
                  service.profile == route.rawValue, service.origin == "https://slides.googleapis.com",
                  service.accepts(account), account.text("method") == "oauth",
                  account["scopes"] == .array([.string("file")]),
                  account.strings("serviceOperations").contains(route.operation),
                  binding["dataPurposes"] == nil || binding.strings("dataPurposes").contains("display"),
                  binding["resourcePurposes"] == nil || binding["resourcePurposes"] == .null ||
                      binding["resourcePurposes"]?[id]?.arrayValue?.contains(.string("display")) == true
            else { return false }
            return true
        }
    }

    func privateBitmap(_ action: ComponentJSON, page: ComponentJSON) -> ServiceBitmapPreview? {
        nativeHostOperation(action,page:page).flatMap { ServiceBitmapPreview($0) }
    }

    /// The sheet may still be open when a catalog update removes a
    /// resource purpose. Do not retain the action payload or account.
    func permitsOpenBitmap(_ item: ComponentFilePreview, page: ComponentJSON) -> Bool {
        if isNextcloudFiles(page) {
            guard let files = storageContext(page)?.nextcloud else { return false }
            return item.epoch == epoch && !files.allowed.isDisjoint(with:["preview","previewfile"])
        }
        guard let route = item.serviceBitmap else { return true }
        let name = ComponentJSON.string(route.operation)
        let action = ComponentJSON.object(["id":name,"operation":name])
        return item.epoch == epoch && privateBitmap(action,page:page) == route && storageRead(action,page:page)
    }

    func storageRead(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page), op["execution"]?.text("capability") == "service",
              op["execution"]?.text("action") == "read" else { return false }
        if let route = ServiceBitmapPreview(op) {
            return permitsBitmap(route,operation:op,action:action,page:page)
        }
        // Public lookups never mutate the separately authorized bookmark list.
        if let bookmarks = KnowledgeBookmarks(self, page: page) { return bookmarks.isLookup(op) }
        if op["execution"]?["profile"]?.fieldID == "paperless" {
            guard let access = serviceDocuments(page), access.service == "paperless" else { return false }
            return access.allowed.contains(op.fieldID)
        }
        guard let storage = storageContext(page) else { return false }
        return storage.accepts(op)
    }

    /// A host can return a preview synchronously or after the original
    /// approval. Never choose this route just from the shape of the output.
    func isDrivePreview(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page),
              op["execution"]?.text("capability") == "service" else { return false }
        if ServiceBitmapPreview(op) != nil { return true }
        switch (op["execution"]?["profile"]?.fieldID, op.fieldID) {
        case ("paperless","preview"), ("dropbox","preview"), ("onedrive","preview"), ("googledrive","preview"), ("webdav","previewfile"),
             ("nextcloud","previewfile"): return true
        default: return false
        }
    }

    func consumeFilePreview(_ output: inout ComponentJSON, action: ComponentJSON, page: ComponentJSON,
                            submittedEpoch: UUID) throws -> ComponentFilePreview {
        guard submittedEpoch == epoch else { throw CancellationError() }
        if isNextcloudFiles(page) {
            defer { output = .null }
            let staged = action.fieldID == "preview" && nativeFileAction(action,page:page) == "preview"
            let remote = action.fieldID == "previewfile" && storageRead(action,page:page) && isDrivePreview(action,page:page)
            var keys: Set<String> = ["name","size","kind","mediaType","preview"]
            if staged { keys.insert("file") }
            guard staged || remote, action.fieldID == action.text("operation"),
                  storageContext(page)?.nextcloud?.allowed.contains(action.fieldID) == true,
                  output.text("kind") == "staged", Set(output.objectValue?.keys.map { $0 } ?? []) == keys
            else { throw ServerError.invalidResponse }
            return try ComponentFilePreview(output,action:"preview",epoch:epoch)
        }
        if isDrivePreview(action,page:page) {
            guard storageRead(action,page:page), let op = nativeHostOperation(action,page:page),
                  op.strings("availability") == ["view"],
                  op["output"]?["properties"]?["preview"]?["type"] == .string("object"),
                  output["kind"] == .string("staged"), output["file"] == nil, output["handle"] == nil
            else { throw ServerError.invalidResponse }
            if let route = ServiceBitmapPreview(op) {
                guard route.accepts(output) else { throw ServerError.invalidResponse }
                let preview = try ComponentFilePreview(output,action:"preview",epoch:epoch,serviceBitmap:route)
                output = .null
                return preview
            }
            if op["execution"]?["profile"]?.fieldID == "paperless" {
                guard output["preview"]?.text("type") == "bitmap",
                      ["application/pdf","image/png","image/jpeg"].contains(output.text("mediaType")),
                      Set(output.objectValue?.keys.map { $0 } ?? []) == ["name","size","kind","mediaType","preview"]
                else { throw ServerError.invalidResponse }
            }
        } else if nativeFileAction(action,page:page) != "preview" {
            throw ServerError.invalidResponse
        }
        let preview = try ComponentFilePreview(output,action:"preview",epoch:epoch)
        // Keep an H1 descriptor for WebDAV's subsequent explicit save. Pixels
        // and private text never enter form.result, controls or the clipboard.
        output = output.updating("preview",nil).updating("transfer",nil)
        return preview
    }
}

extension ComponentStorageContext {
    /// Remote browsing does not require permission to list the Mac. An
    /// optional file source must stay absent until both grants exist.
    func allowedSources(_ page: ComponentPage, connector: ComponentJSON) -> Set<String> {
        if let nextcloud {
            return Set(page.sources.filter { nextcloud.accepts($0,readOnly:true) }.map(\.fieldID))
        }
        let localRoles = profile.fileRoles(account)
        let hasLocalGrant = localRoles.contains { role in
            guard let grant = binding["fileSelections"]?[role],
                  grant["resource"] == binding.items("resources").first else { return false }
            let actions = Set(grant.strings("actions"))
            return role == "output" ? actions == ["create"] :
                !actions.isEmpty && actions.isSubset(of:["read","list"])
        }
        let operations = connector.items("operations")
        return Set(page.sources.compactMap { source in
            guard let op = operations.first(where:{ $0.fieldID == source.text("operation") }),
                  let exec = op["execution"], exec.text("adapter") == "host",
                  exec.text("capability") == "file", exec.text("action") == "list" else { return source.fieldID }
            return hasLocalGrant && accepts(op) ? source.fieldID : nil
        })
    }
}

extension ComponentClient {
    func storageSources(_ page: ComponentPage, binding: ComponentJSON) -> Set<String>? {
        if let access = serviceDocuments(binding) {
            return Set(page.sources.filter(access.permitsSource).map(\.fieldID))
        }
        if let bookmarks = KnowledgeBookmarks(self, page: binding) {
            return bookmarks.sources(page, client: self, binding: binding)
        }
        // A system lookup is independent of the personal vocabulary dataset.
        // Probing an ungranted history read on refresh would purge the definition.
        if let connector = bindings.first(where: { $0["id"] == binding["connector"] }),
           connector["apple"]?.text("profile") == "apple.dictionary",
           let package = installations.first(where: { $0["id"] == binding["installation"] }),
           let definition = package["connectors"]?[connector.text("entry")] {
            let operations = definition.items("operations")
            return Set(page.sources.compactMap { source in
                let operation = source.text("operation")
                guard let execution = operations.first(where: { $0.fieldID == operation })?["execution"],
                      execution.text("adapter") == "storage" else { return source.fieldID }
                guard connector.strings("operations").contains(operation) else { return nil }
                if let slots = connector["slots"] {
                    guard let grant = slots[execution.text("slot")], grant.strings("permissions").contains("read"),
                          grant["dataset"] != nil,
                          grant["fields"] == nil || grant["fields"]?[execution.text("collection")] != nil else { return nil }
                } else if connector["dataset"] == nil { return nil }
                return source.fieldID
            })
        }
        if isNextcloudFiles(binding), storageContext(binding) == nil { return [] }
        guard let storage = storageContext(binding),
              let package = installations.first(where:{ $0.fieldID == binding.text("installation") }),
              let connector = package["connectors"]?[storage.binding.text("entry")] else { return nil }
        return storage.allowedSources(page,connector:connector)
    }
}

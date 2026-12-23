import AidesCore
import Foundation

struct ComponentStorageContext: Equatable {
    let profile: ComponentStorageProfile
    let account: ComponentJSON
    let binding: ComponentJSON

    func accepts(_ operation: ComponentJSON) -> Bool {
        binding.strings("operations").contains(operation.fieldID) &&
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
              }), let profile = ComponentStorageProfile.account(account),
              profile.acceptsResources(connector.strings("resources")) else { return nil }
        return ComponentStorageContext(profile:profile,account:account,binding:connector)
    }

    func storageRead(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page), op["execution"]?.text("capability") == "service",
              op["execution"]?.text("action") == "read", let storage = storageContext(page)
        else { return false }
        return storage.accepts(op)
    }

    /// A host can return a preview synchronously or after the original
    /// approval. Never choose this route just from the shape of the output.
    func isDrivePreview(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page), op.fieldID == "preview",
              op["execution"]?.text("capability") == "service",
              op["execution"]?["profile"]?.fieldID == "onedrive" else { return false }
        return true
    }

    func consumeFilePreview(_ output: inout ComponentJSON, action: ComponentJSON, page: ComponentJSON,
                            submittedEpoch: UUID) throws -> ComponentFilePreview {
        guard submittedEpoch == epoch else { throw CancellationError() }
        if isDrivePreview(action,page:page) {
            guard storageRead(action,page:page), let op = nativeHostOperation(action,page:page),
                  op.strings("availability") == ["view"],
                  op["output"]?["properties"]?["preview"]?["type"] == .string("object"),
                  output["kind"] == .string("staged"), output["file"] == nil, output["handle"] == nil
            else { throw ServerError.invalidResponse }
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

import AidesCore
import Foundation

/// Retain identities, never document data or bearer credentials. A missing
/// grant on a recognized page disables actions instead of using the generic path.
struct ServiceDocumentAccess: Equatable {
    let service: String
    let resource: String
    let account: String
    let epoch: UUID
    let allowed: Set<String>

    static func allowedOnPage(_ entry: String, service: String, kind: String) -> Set<String> {
        switch (service,kind,entry) {
        case ("immich","view","immich"): ["browse","preview","create","add","remove"]
        case ("immich","view","transfer"): ["browse","list","read","upload","download"]
        case ("paperless","view","archive"): ["search","versions","preview","compare","update"]
        case ("paperless","view","import"): ["count","list","read","upload","task"]
        case ("paperless","widget","counts"): ["count"]
        case ("wordpress","view","media"): ["list","read","upload"]
        default: []
        }
    }

    func notice(on page: ComponentJSON) -> String? {
        if service == "immich" { return immichNotice(on:page) }
        if page.text("entry") == "archive" {
            return allowed.contains("search") ? nil : L10n.text("Allow document search for this category in Area Settings.")
        }
        if page.text("entry") == "import" || page.text("entry") == "media" {
            if service == "paperless" && !allowed.contains("count") {
                return L10n.text("Allow category counts in Area Settings to verify the upload destination.")
            }
            if !allowed.contains("upload") {
                return L10n.text("To upload, choose a source in Area Settings and allow listing, reading and uploading files.")
            }
            return nil
        }
        return allowed.isEmpty ? L10n.text("Permission denied.") : nil
    }

    func permitsSource(_ source: ComponentJSON) -> Bool {
        let operation = source.text("operation")
        if service == "immich" {
            return source.fieldID == operation && allowed.contains(operation) && ["browse","list"].contains(operation)
        }
        return allowed.contains(operation) && ["search","count","list"].contains(operation)
    }

    func request(_ action: ComponentJSON, row: ComponentJSON, data: [String:ComponentJSON],
                 page: ComponentPage, form: inout ComponentActionForm) throws -> ComponentJSON {
        let operation = action.text("operation")
        let prior = form.actionID.flatMap { page.action($0) }?.text("operation")
        let reviewed = form.submittedRow == row && form.submittedFields == form.fields
        let result = form.result
        let input = try form.begin(action,row:row,data:data,page:page)
        let invalid = ComponentPage.Invalid.missingValue
        guard allowed.contains(operation), page.action(action.fieldID) == action else { throw invalid }

        if service == "immich" {
            try validateImmich(operation,input:input,row:row,data:data,fields:form.fields)
            if operation != "read" && operation != "upload" { return input }
        }
        if operation == "read" || operation == "upload" {
            guard data["list"]?.items("items").contains(row) == true,
                  row.text("handle").utf8.count == 64, !row.text("name").isEmpty,
                  input["handle"] == row["handle"] else { throw invalid }
            if operation == "read" {
                guard input == .object(["handle":.string(row.text("handle"))]) else { throw invalid }
                return input
            }
            guard reviewed, prior == "read", let result, result["handle"] == row["handle"],
                  result.text("name").utf8.elementsEqual(row.text("name").utf8),
                  result.text("digest").wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  input["digest"] == result["digest"], input.text("name").utf8.elementsEqual(row.text("name").utf8),
                  input["resource"] == .string(resource) else { throw invalid }
            if service == "wordpress" {
                guard input["alt"] == form.fields["alt"] else { throw invalid }
            } else if service == "paperless" && data["count"]?["resource"] != input["resource"] { throw invalid }
            return input
        }

        guard service == "paperless", input["resource"] == .string(resource) else { throw invalid }
        if operation == "task" {
            guard data["count"]?["resource"] == input["resource"], !input.text("reference").isEmpty else { throw invalid }
            if row == .null {
                guard input["reference"] == form.fields["reference"] else { throw invalid }
            } else {
                guard reviewed, prior == "upload" || prior == "task", input["reference"] == result?["reference"]
                else { throw invalid }
            }
            return input
        }
        guard let listing = data["search"], listing["resource"] == input["resource"],
              listing.items("items").contains(row), let id = row["id"]?.intValue, id > 0,
              !row.text("version").isEmpty, input["id"] == row["id"], input["version"] == row["version"]
        else { throw invalid }
        if operation == "preview" {
            guard let revision = input["revision"]?.stringValue,
                  revision.isEmpty || ServiceUploadSelection.validID(revision,entry:service),
                  input["revision"] == form.fields["revision"], input["original"]?.boolValue != nil,
                  input["original"] == form.fields["original"], input["page"] == form.fields["previewPage"],
                  (1...500).contains(input["page"]?.intValue ?? 0) else { throw invalid }
        }
        if operation == "compare" || operation == "update" {
            guard row.flag("editable") else { throw invalid }
            if operation == "update" {
                guard reviewed, prior == "compare", let result, !result.text("review").isEmpty,
                      input["review"] == result["review"] else { throw invalid }
            }
        }
        return input
    }
}

extension ComponentClient {
    func serviceDocuments(_ page: ComponentJSON) -> ServiceDocumentAccess? {
        guard let binding = bindings.first(where:{ $0["id"] == page["connector"] }) else { return nil }
        let entry = binding.text("entry")
        guard entry == "immich" || entry == "paperless" || (entry == "wordpress" && page.text("entry") == "media") else { return nil }
        let accountID = binding.text("connection")
        let resource = ServiceUploadSelection.resource(binding)
        let denied = ServiceDocumentAccess(service:entry,resource:"",account:accountID,epoch:epoch,allowed:[])
        guard let resource, page.flag("enabled"), bindings.contains(page), !pagePresentation(page).needsReview,
              let account = connections.first(where:{ $0.fieldID == accountID }),
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              package["manifest"]?.fieldID == ComponentServiceSource.source(entry)?.component, !package.flag("invalid"), !package.flag("incompatible"),
              let service = ServiceResourceSelection(connector:package["connectors"]?[entry],
                  entry:entry,installation:package.fieldID), service.profile == entry,
              binding["dataPurposes"] == nil || binding.strings("dataPurposes").contains("display"),
              binding["resourcePurposes"] == nil || binding["resourcePurposes"] == .null ||
                binding["resourcePurposes"]?[resource]?.arrayValue?.contains(.string("display")) == true
        else { return denied }
        var allowed = service.permitted(account).intersection(binding.strings("operations"))
            .intersection(ServiceDocumentAccess.allowedOnPage(page.text("entry"),service:entry,kind:page.text("kind")))
        if entry == "immich" {
            allowed = ImmichSelection.available(binding,allowed:allowed)
        } else if !ServiceUploadSelection.transfer.isSubset(of:allowed) || !ServiceUploadSelection.hasSource(binding) ||
            (entry == "paperless" && !allowed.contains("count")) {
            allowed.subtract(ServiceUploadSelection.transfer)
        }
        return ServiceDocumentAccess(service:entry,resource:resource,account:accountID,epoch:epoch,allowed:allowed)
    }
}

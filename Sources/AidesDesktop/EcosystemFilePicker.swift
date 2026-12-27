import AidesCore
import AppKit
import SwiftUI

/// Never serialized into the binding. The host separately redeems an
/// expiring, device-specific proof for the matching file and connection.
struct EcosystemPickedFile {
    let scope: EcosystemPickerScope
    let id: String
    let editable: Bool
    let operations: Set<String>
    let expires = ContinuousClock.now + .seconds(890)

    init(_ result: ComponentJSON, scope: EcosystemPickerScope, callback: String) throws {
        guard let id = result["selectedID"]?.stringValue, GoogleOfficeFile.valid(id),
              let query = URLComponents(string:callback)?.queryItems,
              query.filter({ $0.name == "picked_file_ids" }).compactMap(\.value) == [id],
              let editable = result["editable"]?.boolValue,
              let allowed = ReviewedAccountConsent.scopes(result["operations"]),
              Set(allowed).isSubset(of:scope.account.strings("serviceOperations")),
              result.objectValue?.count == 3 else { throw ServerError.invalidResponse }
        self.scope = scope
        self.id = id
        self.editable = editable
        // The local H1 directory handle belongs to the manual export
        // operation. The server must never advertise it as an OAuth scope.
        var operations = Set(allowed)
        if !scope.product.agent, operations.contains("export") { operations.insert("list") }
        self.operations = operations
    }
}

struct EcosystemPickerScope: Equatable {
    let workspace: ComponentJSON
    let area: UUID
    let account: ComponentJSON
    let product: GoogleOfficeFile
    let revision: Int
    let epoch: UUID

    var fields: ComponentClient.Payload {
        ["workspaceID":workspace,"area":.string(area.uuidString),"installation":.string(account.text("installation")),
         "connection":.string(account.fieldID),"entry":.string(product.rawValue),"revision":.number(Double(revision)),
         "hostCapabilities":HostCapability.advertisement]
    }

    @MainActor
    func current(_ client: ComponentClient) -> Bool {
        client.catalog?["workspaceID"] == workspace && client.area == area && client.areaEnabled &&
        client.project == nil && client.revision == revision && client.epoch == epoch &&
        client.availableAccounts.contains(account) && account.text("method") == "oauth" &&
        account.text("entry") == product.rawValue && account.text("declaration") == product.rawValue &&
        account.strings("scopes") == ["file"] && client.members.contains {
            $0.fieldID == account.text("installation") && !$0.flag("invalid")
        }
    }

    struct AccountMismatch: Error {}
    struct Unavailable: Error {}

    @MainActor
    func pick(_ client: ComponentClient, in workspaceModel: Workspace) async throws -> EcosystemPickedFile? {
        let session = try ComponentOAuthSession.capture(workspaceModel,id:workspace,officePicker:self)
        func check() throws {
            try Task.checkCancellation()
            try session.check()
            guard current(client) else { throw CancellationError() }
        }
        try check()
        // Both local and paired clients require modern workspace account callbacks.
        let info = try await ComponentAccountAccess.discover(client:client,installation:account.text("installation"),
            entry:product.rawValue,workspace:workspace,local:false,standard:false)
        try check()
        let choice = ComponentJSON.object(["id":.string(product.rawValue),"origin":.string(account.text("origin"))])
        guard let profile = info.profile(entry:product.rawValue,choice:choice,standard:false),
              profile.text("ecosystem") == "google", profile.flag("pickerEnabled"),
              profile["scopeMap"] == .object(["file":.string("https://www.googleapis.com/auth/drive.file")]),
              profile.strings("requiredScopes") == ["openid"], let registration = profile["pickerClientID"]?.stringValue
        else { throw Unavailable() }
        let listener = try await OAuthLoopbackReceiver(.officePicker(product),timeout:.seconds(300))
        defer { listener.close() }
        var input = fields
        input["port"] = .number(Double(listener.port))
        try check()
        let start = try await Task {
            try session.check()
            return try await session.begin(input)
        }.value
        guard let flow = start["flow"], UUID(uuidString:flow.stringValue ?? "") != nil else { throw ServerError.invalidResponse }
        do {
            try check()
            guard let url = URL(string:start.text("authorization"),encodingInvalidCharacters:false),
                  let items = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                  items.first(where:{ $0.name == "client_id" })?.value == registration
            else { throw ServerError.invalidResponse }
            try listener.arm(authorizationURL:url)
            guard NSWorkspace.shared.open(url) else { throw ComponentAccountAccess.Failure.browser }
            let response = try await listener.receive()
            listener.close()
            try check()
            var payload = fields
            payload["flow"] = flow
            payload["response"] = .string(response.rawTarget)
            let result = try await client.request("ecosystemPickerFinish",payload)
            try check()
            if response.denied, result == .object(["denied":.bool(true)]) { return nil }
            guard !response.denied else { throw ServerError.invalidResponse }
            if result == .object(["accountMismatch":.bool(true)]) { throw AccountMismatch() }
            return try EcosystemPickedFile(result,scope:self,callback:response.rawTarget)
        } catch {
            listener.close()
            await Task { await session.cancel(flow) }.value
            throw error
        }
    }
}

struct EcosystemFilePicker: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let account: ComponentJSON
    @Binding var draft: BindingDraft
    @Binding var choosing: Bool
    @ViewState private var request: UUID?
    @ViewState private var message: String?

    static func handles(_ entry: String) -> Bool { GoogleOfficeFile(rawValue:entry) != nil }

    static func valid(_ draft: BindingDraft, account: ComponentJSON?) -> Bool {
        let value = draft.value
        guard let account, let product = GoogleOfficeFile(rawValue:value.text("entry")),
              account.text("entry") == product.rawValue, value.text("connection") == account.fieldID,
              account.text("installation") == value.text("installation") else { return false }
        let operations = value.strings("operations")
        if value["resources"] == .array([]) {
            return !product.agent && operations == ["create"] && account.strings("serviceOperations").contains("create")
        }
        guard let pick = draft.ecosystemFile, pick.scope.account == account, pick.scope.product == product,
              value.text("area") == pick.scope.area.uuidString, ContinuousClock.now < pick.expires,
              value["resources"] == .array([.string(pick.id)]), !operations.isEmpty else { return false }
        return pick.operations.isSuperset(of:operations)
    }

    private var scope: EcosystemPickerScope? {
        guard let identity = client.catalog?["workspaceID"], let area = client.area,
              let product = GoogleOfficeFile(rawValue:account.text("entry")),
              draft.value.text("area") == area.uuidString, draft.value.text("connection") == account.fieldID,
              draft.value.text("entry") == product.rawValue else { return nil }
        let value = EcosystemPickerScope(workspace:identity,area:area,account:account,product:product,
                                         revision:revision,epoch:client.epoch)
        return value.current(client) ? value : nil
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L10n.text("Choose one file with the connected Google account. Google may grant edit access. Aides uses only the operations you allow."))
                .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
            if scope?.product.agent == true {
                Text(L10n.text("This grant is for the separate Agent project. Approved Agent actions use Google Workspace MCP."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if let selected = draft.value.strings("resources").first {
                SettingsDetail(ccText("File ID", "文件编号"), value: selected)
                if let pick = draft.ecosystemFile, pick.scope == scope, pick.id == selected {
                    Text(pick.editable ? L10n.text("Google allows edits to this file.") :
                        L10n.text("This file is read-only. Select a read operation or choose another file."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                } else {
                    Text(L10n.text("Choose the file again to verify access before saving."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            } else if scope?.product.agent == false && account.strings("serviceOperations").contains("create") {
                Text(L10n.text("To create new files only, leave the file empty and select only Create."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            if scope == nil {
                Text(ccText("Check the Google connection before choosing a file.", "选择文件前，请检查 Google 连接。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            SettingsActions {
                if request != nil {
                    ProgressView(L10n.text("Choose one file in your browser.")).controlSize(.small)
                    Button(L10n.text("Cancel")) { request = nil; choosing = false }
                } else {
                    Button(L10n.text("Choose a Google file…")) {
                        guard scope != nil else { return }
                        choosing = true
                        message = nil
                        request = UUID()
                    }.disabled(scope == nil).accessibilityIdentifier("office-picker-" + account.text("entry"))
                    if !draft.value.strings("resources").isEmpty {
                        Button(L10n.text("Clear file selection")) {
                            draft.ecosystemFile = nil
                            draft.value = draft.value.updating("resources",.array([])).updating("operations",.array([]))
                                .updating("eligible",.bool(false))
                            message = nil
                        }
                    }
                }
            }
            if let message {
                Text(message).desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
            }
        }
        .onDisappear { request = nil; choosing = false }
        .task(id:request) {
            guard let request else { return }
            await select(request)
        }
        .task(id:draft.ecosystemFile?.expires) {
            guard let pick = draft.ecosystemFile else { return }
            do { try await Task.sleep(until:pick.expires,clock:.continuous) } catch { return }
            if draft.ecosystemFile?.expires == pick.expires { draft.ecosystemFile = nil }
        }
    }

    private func select(_ id: UUID) async {
        defer { if request == id { request = nil; choosing = false } }
        guard let scope else { return }
        do {
            let result = try await scope.pick(client,in:workspace)
            guard !Task.isCancelled, request == id, self.scope == scope else { return }
            guard let result else { message = L10n.text("Google file selection was cancelled."); return }
            let same = draft.value.strings("resources") == [result.id]
            let kept = same ? draft.value.strings("operations").filter(result.operations.contains) : []
            draft.ecosystemFile = result
            draft.value = draft.value.updating("resources",.array([.string(result.id)]))
                .updating("operations",.array(kept.map(ComponentJSON.string)))
                .updating("eligible",same ? draft.value["eligible"] : .bool(false))
        } catch {
            guard !Task.isCancelled, request == id, self.scope == scope else { return }
            if error is EcosystemPickerScope.AccountMismatch {
                message = L10n.text("You chose a different Google account. No item was linked. Check that account’s permissions at Google, then choose the account connected to Aides.")
            } else if error is EcosystemPickerScope.Unavailable {
                message = L10n.text("This host has no approved Google Picker configuration for this connection.")
            } else {
                message = L10n.text("Could not verify the file. Check your account and choose a matching Docs, Sheets or Slides file again.")
            }
        }
    }
}

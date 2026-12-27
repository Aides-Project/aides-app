import AidesCore
import AppKit
import SwiftUI

struct GoogleDriveSelection: Equatable {
    let scope: GoogleDriveChoiceScope
    let item: GoogleDriveChoice

    func matches(_ scope: GoogleDriveChoiceScope?, binding: ComponentJSON) -> Bool {
        self.scope == scope && binding.strings("resources") == [item.id]
    }

    func roles(_ account: ComponentJSON?) -> Set<String> {
        let roles = ComponentStorageProfile.googledrive.fileRoles(account)
        return item.folder ? roles : roles.subtracting(["source"])
    }

    /// A connection is only the upper bound. Files on the workspace host
    /// need their own read or create grants and explicit file operations.
    func problem(_ value: ComponentJSON, files: ComponentFileChoices) -> String? {
        let operations = Set(value.strings("operations"))
        guard operations.contains("browse") else { return L10n.text("Allow browsing to open this location.") }
        func grant(_ role: String) -> Set<String> {
            guard !files.removed.contains(role) else { return [] }
            if files.roles.contains(role) { return role == "source" ? files.actions : ["create"] }
            guard let grant = value["fileSelections"]?[role], grant["resource"] == .string(item.id) else { return [] }
            return Set(grant.strings("actions"))
        }
        let source = grant("source")
        if !item.folder && (!source.isEmpty || !operations.isDisjoint(with:["upload","read"])) {
            return L10n.text("Choose a Google Drive folder to upload files.")
        }
        // Files can copy between approved locations without gaining a
        // permanent source or output directory on the workspace host.
        if operations.contains("read") || (operations.contains("upload") && !source.isEmpty) {
            guard operations.isSuperset(of:["list","read"]), source == ["list","read"] else {
                return L10n.text("Choose a host source and allow listing and reading in both the source and operations.")
            }
        }
        let output = grant("output")
        if operations.contains("export") || (operations.contains("download") && !output.isEmpty) {
            guard operations.contains("list"), output == ["create"] else {
                return L10n.text("Choose a host output folder and allow the list operation to save a new copy.")
            }
        }
        return nil
    }

    @MainActor
    func verify(_ client: ComponentClient) async throws {
        let page = try await scope.choices(client,selectedID:item.id)
        guard page.status == .ok, page.items == [item] else { throw ServerError.invalidResponse }
    }
}

struct GoogleDriveResourcePicker: View {
    let workspace: Workspace
    let client: ComponentClient
    let scope: GoogleDriveChoiceScope
    @Binding var draft: BindingDraft
    @Binding var files: ComponentFileChoices
    @Binding var selection: GoogleDriveSelection?
    @Binding var choosing: Bool

    private enum Request: Equatable {
        case discover, list([Int]), authorize, select(GoogleDriveChoice)
    }
    @ViewState private var request: Request? = .discover
    @ViewState private var candidate: GoogleDriveSelection?
    @ViewState private var availability: GoogleDriveChoiceScope.Availability?
    @ViewState private var page: GoogleDriveChoicePage?
    @ViewState private var offsets: [Int] = []
    @ViewState private var failure: String?
    @ViewState private var accountMismatch = false
    @ViewState private var status: GoogleDriveChoicePage.Status?

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L10n.text("Only items authorized for Aides appear here. Choosing a folder does not grant access to all its contents."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if let selection, selection.matches(scope,binding:draft.value) {
                itemLabel(selection.item)
                if let problem = selection.problem(draft.value,files:files) {
                    Text(problem).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                } else if !Set(draft.value.strings("operations")).isDisjoint(with:["download","upload"]) {
                    Text(L10n.text("Files can copy between authorized locations. Copies to or from the workspace host require separate output or source access."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
            if let candidate, candidate.scope == scope, scope.current(client), request == nil {
                Divider()
                DesktopSectionHeader(L10n.text("Review the Google Drive item"))
                itemLabel(candidate.item)
                Text(L10n.text("Changing the item clears previous operation and file permissions. Uploads and downloads create new files only."))
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                SettingsActions {
                    Button(L10n.text("Cancel")) { self.candidate = nil }
                    Button(L10n.text("Use this item")) {
                        guard candidate.scope == scope, scope.current(client), draft.value.text("connection") == scope.connection,
                              self.candidate == candidate, request == nil else { return }
                        // Reconfirm the same provider ID and metadata after review.
                        request = .select(candidate.item)
                    }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("drive-confirm-item")
                }
            } else if request != nil {
                SettingsActions {
                    ProgressView().controlSize(.small)
                    if request == .authorize {
                        Text(L10n.text("Choose one item in your browser with the same Google account."))
                            .desktopUIFont(.callout)
                    }
                    Button(L10n.text("Cancel")) { request = nil; candidate = nil }
                }
            } else if !scope.current(client) {
                Text(ccText("The connection changed. Reopen this setting to verify access.",
                            "连接已变更。请重新打开此设置以核实访问权限。")).foregroundStyle(DesktopWarning())
            } else if availability == nil || availability == .unavailable {
                if let failure {
                    Text(failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                Button(L10n.text("Retry")) { request = .discover }
            } else {
                Button(L10n.text("Choose from authorized items…")) { request = .list([0]) }
                if availability == .authorizedOnly {
                    Text(L10n.text("Google Picker is unavailable on this host. You can still select previously authorized items."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                } else {
                    Button(L10n.text("Authorize another Google Drive item…")) { request = .authorize }
                }
                if let page { list(page) }
            }
            if accountMismatch {
                Text(L10n.text("You chose a different Google account. No item was linked. Check that account’s permissions at Google, then choose the account connected to Aides."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal:false,vertical:true)
            } else if availability != nil && availability != .unavailable, let failure {
                Text(failure).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            } else if let status, let message = status.message {
                Text(message).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if candidate == nil {
                Text(L10n.text("Changing the item clears previous operation and file permissions. Uploads and downloads create new files only."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        }
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .accessibilityIdentifier("drive-resource-picker")
        .task(id:request) {
            if let request { await perform(request) }
        }
        .onChange(of: request != nil || candidate != nil, initial: true) { _, value in choosing = value }
        .onChange(of: scope.current(client), initial: true) { _, live in
            if !live { candidate = nil; page = nil; request = nil; availability = nil }
        }
        .onChange(of: scope) { candidate = nil; page = nil; offsets = []; request = .discover }
        .onDisappear { page = nil; candidate = nil; choosing = false }
    }

    @ViewBuilder private func list(_ page: GoogleDriveChoicePage) -> some View {
        if !page.items.isEmpty {
            DesktopPicker(L10n.text("Authorized files and folders"), selection: Binding<String?>(
                get: { candidate?.item.id },
                set: { id in
                    guard scope.current(client), draft.value.text("connection") == scope.connection,
                          request == nil, let item = page.items.first(where: { $0.id == id }),
                          self.page?.items.contains(item) == true else { return }
                    candidate = GoogleDriveSelection(scope: scope, item: item)
                }
            ), options: page.items.map { item in
                DesktopOption<String?>(item.id, item.title, systemImage: item.folder ? "folder" : "doc",
                    detail: page.items.contains { $0.id != item.id && $0.title.caseInsensitiveCompare(item.title) == .orderedSame }
                        ? identity(item) : nil)
            }, showsLabel: false)
        }
        SettingsActions {
            if offsets.count > 1 {
                Button(L10n.text("Previous")) { request = .list(Array(offsets.dropLast())) }
            }
            if let next = page.next {
                Button(L10n.text("Next")) { request = .list(offsets + [next]) }
            }
            Button(L10n.text("Close")) { self.page = nil; status = nil }
        }
    }

    private func identity(_ item: GoogleDriveChoice) -> String {
        [item.driveID, item.id].compactMap { $0 }.joined(separator:" / ")
    }

    private func itemLabel(_ item: GoogleDriveChoice) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Label(item.title,systemImage:item.folder ? "folder" : "doc").desktopUIFont(.headline)
            DisclosureGroup(L10n.text("Technical details")) {
                if let drive = item.driveID { SettingsDetail(ccText("Drive ID", "云盘编号"), value: drive) }
                SettingsDetail(ccText("Item ID", "项目编号"), value: item.id)
            }.desktopUIFont(.caption)
        }.accessibilityElement(children:.contain)
    }

    private func perform(_ action: Request) async {
        guard action == request, scope.current(client) else { return }
        defer { if !Task.isCancelled && action == request { request = nil } }
        page = nil
        status = nil
        accountMismatch = false
        failure = nil
        do {
            let response: GoogleDriveChoicePage
            switch action {
            case .discover:
                selection = nil
                let access = try await ComponentAccountAccess.discover(client:client,installation:scope.installation,
                    entry:"googledrive",workspace:scope.workspace,local:workspace.isLocalMode,standard:false)
                try Task.checkCancellation()
                guard scope.current(client) else { return }
                availability = GoogleDriveChoiceScope.availability(access)
                if availability == .unavailable {
                    failure = GoogleDrivePurpose.view.unavailable(access.availability)
                    return
                }
                guard let id = draft.value.strings("resources").first else { return }
                response = try await scope.choices(client,selectedID:id)
            case .list(let history):
                response = try await scope.choices(client,offset:history.last ?? 0)
            case .authorize:
                guard case .picker(let registration) = availability else { return }
                let session = try ComponentOAuthSession.capture(workspace,id:scope.workspace,picker:scope)
                guard let chosen = try await scope.pick(client,registration:registration,session:session,open:{ NSWorkspace.shared.open($0) })
                else { return }
                response = chosen
            case .select(let item):
                response = try await scope.choices(client,selectedID:item.id)
                if response.status == .ok && response.items.first != item { throw ServerError.invalidResponse }
            }
            try Task.checkCancellation()
            guard scope.current(client), action == request, draft.value.text("connection") == scope.connection else { return }
            status = response.status
            if case .list(let history) = action, [.ok,.partial,.empty].contains(response.status) {
                offsets = history
                page = response
            } else if response.status == .ok, let item = response.items.first {
                let value = GoogleDriveSelection(scope: scope, item: item)
                if action == .authorize {
                    candidate = value
                } else if case .select = action {
                    guard candidate == value else { throw ServerError.invalidResponse }
                    draft.selectStorage(.googledrive,account:scope.connection,folder:item.id,files:&files)
                    candidate = nil
                    selection = value
                } else if action == .discover, value.matches(scope, binding: draft.value) {
                    selection = value
                }
            } else {
                candidate = nil
                if action == .discover || response.status == .restricted { selection = nil }
            }
        } catch {
            guard !Task.isCancelled, request == action, scope.current(client) else { return }
            candidate = nil
            if action == .discover { selection = nil }
            accountMismatch = error is GoogleDriveChoiceScope.AccountMismatch
            if action == .discover && availability == nil {
                failure = ComponentAccountAccess.Failure.message(error,browser:true)
            } else if action != .authorize, let state = ExternalServiceState.classify(error) {
                failure = state.message
            } else {
                // A lost Picker reply can follow a committed grant. Reload before retrying.
                status = .unavailable
            }
        }
    }
}

extension GoogleDriveChoicePage.Status {
    var message: String? {
        switch self {
        case .ok: nil
        case .empty: L10n.text("No authorized items were found. Other files may still exist in Google Drive.")
        case .partial: L10n.text("Only some authorized items could be listed. Try again for the rest.")
        case .restricted: L10n.text("Check this Google Drive connection and its file permissions, then try again.")
        case .rateLimited: L10n.text("Google Drive has limited requests. Try again later.")
        case .unavailable: L10n.text("The choice could not be verified. Reload authorized items before trying again.")
        }
    }
}

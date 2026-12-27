import AidesCore
import SwiftUI

/// Only the authenticated directory may supply a repository row. The host
/// rechecks every identifier when saving the binding and again before use.
struct GitHubRepositoryDirectory {
    struct Repository: Identifiable, Equatable {
        let id: Int
        let installation: Int
        let fullName: String
        let raw: ComponentJSON

        init?(_ row: ComponentJSON) {
            let fields = ["userID","appID","installationID","ownerID","repositoryID"]
            guard Set(row.objectValue?.keys.map { $0 } ?? []) == Set(fields + ["owner","repo","scopes"]),
                  fields.allSatisfy({ (1..<(1 << 53)).contains(row[$0]?.intValue ?? 0) }),
                  let id = row["repositoryID"]?.intValue, let installation = row["installationID"]?.intValue,
                  GitHubRepositoryDirectory.validLogin(row.text("owner")),
                  row.text("repo").wholeMatch(of: /[A-Za-z0-9_.-]{1,100}/) != nil,
                  ![".",".."].contains(row.text("repo")),
                  !row.strings("scopes").isEmpty, Set(row.strings("scopes")).isSubset(of:GitHubSignIn.permissions),
                  row["scopes"] == .array(Set(row.strings("scopes")).sorted().map(ComponentJSON.string))
            else { return nil }
            self.id = id
            self.installation = installation
            self.raw = row
            fullName = row.text("owner") + "/" + row.text("repo")
        }

        func allowed(account: ComponentJSON) -> Set<String> {
            let scopes = Set(account.strings("scopes")).intersection(raw.strings("scopes"))
            var result = Set<String>()
            if scopes.contains("pulls.read") { result.formUnion(["open-pulls","pull-page","comments","inspect"]) }
            if scopes.contains("checks.read") { result.formUnion(["inspect","checks"]) }
            if scopes.contains("pulls.write") { result.insert("post") }
            return result
        }
    }

    enum Failure: String, Error {
        case unavailable, limit, denied, conflict, failed
        var message: String {
            switch self {
            case .unavailable: L10n.text("GitHub is unavailable. Check the network and try again.")
            case .limit: L10n.text("GitHub could not list every repository. Wait or limit the installation to fewer repositories.")
            case .denied: L10n.text("Check the GitHub account, organization approval and app permissions.")
            case .conflict: L10n.text("Account or Area access changed. Close and reopen this binding.")
            case .failed: L10n.text("The repository list could not be verified. Try again.")
            }
        }
    }

    let login: String
    let rows: [Repository]
    let connection: String
    let epoch: UUID

    static func validLogin(_ login: String) -> Bool {
        login.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,99}/) != nil
    }

    static func account(_ row: ComponentJSON, installation: String) -> Bool {
        guard UUID(uuidString:row.fieldID) != nil, row.text("installation") == installation,
              row.text("entry") == "repository", row.text("origin") == GitHubSignIn.origin else { return false }
        if row["method"] == nil { return row["declaration"] == nil && row["scopes"] == nil }
        return row.text("method") == "oauth" && row.text("declaration") == "account" &&
            !row.strings("scopes").isEmpty && Set(row.strings("scopes")).isSubset(of:GitHubSignIn.permissions)
    }

    init(_ response: ComponentJSON, connection: String, epoch: UUID) throws {
        guard response.text("status") == "ok" else { throw Failure(rawValue:response.text("status")) ?? .failed }
        guard let values = response["repositories"]?.arrayValue, values.count <= 2000,
              Self.validLogin(response.text("login")), (response["userID"]?.intValue ?? 0) > 0 else { throw Failure.failed }
        let rows = values.compactMap(Repository.init)
        guard rows.count == values.count, Set(rows.map(\.id)).count == rows.count,
              Set(rows.map { $0.fullName.lowercased() }).count == rows.count,
              rows.allSatisfy({ $0.raw["userID"] == response["userID"] && $0.raw["appID"] == rows.first?.raw["appID"] })
        else { throw Failure.failed }
        self.rows = rows
        self.connection = connection
        self.epoch = epoch
        login = response.text("login")
    }

    @MainActor static func load(_ client: ComponentClient, account: ComponentJSON, revision: Int) async throws -> Self {
        let epoch = client.epoch
        guard let workspace = client.catalog?["workspaceID"], UUID(uuidString:workspace.stringValue ?? "") != nil,
              let area = client.area, client.areaEnabled, client.project == nil, !client.busy,
              client.revision == revision, client.availableAccounts.contains(account), account.text("method") == "oauth",
              let item = client.installations.first(where:{ $0["id"] == account["installation"] }),
              item.isOfficial, client.isMember(item), GitHubSignIn.matches(item,entry:account.text("entry")),
              Self.account(account,installation:item.fieldID) else { throw Failure.conflict }
        let result = try await client.request("githubRepositories",[
            "workspaceID":workspace,"area":.string(area.uuidString),"revision":.number(Double(revision)),
            "installation":.string(item.fieldID),"entry":.string("repository"),"connection":.string(account.fieldID)
        ])
        guard client.epoch == epoch, client.availableAccounts.contains(account) else { throw Failure.conflict }
        return try Self(result,connection:account.fieldID,epoch:epoch)
    }

    func selection(_ binding: ComponentJSON, epoch: UUID) -> Repository? {
        guard self.epoch == epoch, binding.text("connection") == connection, let row = binding["githubRepository"],
              let value = rows.first(where:{ $0.raw == row }), binding["resources"] == .array([.string(value.fullName)])
        else { return nil }
        return value
    }

    static func valid(_ operations: Set<String>, allowed: Set<String>) -> Bool {
        !operations.isEmpty && operations.isSubset(of:allowed) &&
        operations.contains("open-pulls") == operations.contains("pull-page") &&
        operations.contains("inspect") == !operations.isDisjoint(with:["checks","comments"])
    }

    static func label(_ operation: ComponentJSON) -> String {
        let title: String = switch operation.fieldID {
        case "open-pulls": L10n.text("List open pull requests")
        case "pull-page": L10n.text("Read a pull request page")
        case "inspect": L10n.text("Inspect pull request details")
        case "checks": L10n.text("Read check runs")
        case "comments": L10n.text("Read discussion comments")
        case "post": L10n.text("Post comments with approval")
        default: operation.fieldName
        }
        return operation.updating("name",.string(title)).permissionLabel
    }
}

extension BindingDraft {
    mutating func selectGitHubAccount(_ id: String) {
        guard id != value.text("connection") else { return }
        value = value.updating("connection",id.isEmpty ? nil : .string(id))
        clearGitHubSelection()
    }

    mutating func clearGitHubSelection() {
        value = value.updating("githubRepository",nil).updating("resources",.array([]))
            .updating("operations",.array([])).updating("eligible",.bool(false))
    }

    mutating func selectGitHubRepository(_ choice: GitHubRepositoryDirectory.Repository?) {
        if let choice, value["githubRepository"] == choice.raw, value["resources"] == .array([.string(choice.fullName)]) { return }
        clearGitHubSelection()
        if let choice {
            value = value.updating("githubRepository",choice.raw).updating("resources",.array([.string(choice.fullName)]))
        }
    }
}

struct GitHubRepositoryPicker: View {
    let client: ComponentClient
    let revision: Int
    let account: ComponentJSON
    @Binding var directory: GitHubRepositoryDirectory?
    @Binding var draft: BindingDraft
    @ViewState private var loading = false
    @ViewState private var error: GitHubRepositoryDirectory.Failure?
    @ViewState private var search = ""
    @FocusState private var searching: Bool
    @ViewState private var installation = 0
    @ViewState private var reload = UUID()

    private var visible: GitHubRepositoryDirectory? {
        guard let directory, directory.epoch == client.epoch, directory.connection == account.fieldID,
              client.availableAccounts.contains(account) else { return nil }
        return directory
    }

    var body: some View {
        if let directory = visible {
            SettingsDetail("GitHub", value: "@" + directory.login)
            if directory.rows.isEmpty {
                Text(L10n.text("No accessible repositories. Check the installation and organization approval on GitHub."))
                    .desktopUIFont(.callout)
            } else {
                choices(directory)
            }
        } else if let error {
            Text(error.message).foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
        }
        HStack {
            Button(L10n.text("Reload repositories")) { reload = UUID() }
                .buttonStyle(.desktopFlat).disabled(loading)
            if loading { ProgressView().controlSize(.small) }
        }
        .task(id:reload) { await load() }
        Link(L10n.text("Manage GitHub App installations"),destination:URL(string:"https://github.com/settings/installations")!)
            .desktopLink()
    }

    @ViewBuilder private func choices(_ directory: GitHubRepositoryDirectory) -> some View {
        let selection = directory.selection(draft.value,epoch:client.epoch)
        let groups = Dictionary(grouping:directory.rows,by:\.installation)
        let rows = Self.filtered(groups[installation] ?? [], search: search, keeping: selection?.id)
        let owners = groups.mapValues { $0.first?.raw.text("owner") ?? "" }
        let counts = Dictionary(grouping: owners.values, by: { $0.lowercased() }).mapValues(\.count)
        let installations = groups.keys.sorted().map { id in
            let owner = owners[id] ?? ""
            let duplicate = (counts[owner.lowercased()] ?? 0) > 1
            return DesktopOption(id, duplicate ? owner + " (#" + String(id) + ")" : owner)
        }
        DesktopPicker(L10n.text("App installation"), selection: Binding(get: { installation }, set: { next in
            if next != installation { installation = next; search = ""; draft.clearGitHubSelection() }
        }), options: [DesktopOption(0, L10n.text("None"))] + installations)
        if installation != 0 || draft.value["githubRepository"] != nil {
            VStack(alignment: .leading, spacing: 6) {
                if installation != 0 {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                        TextField(L10n.text("Find a repository"), text: $search)
                            .focused($searching).accessibilityIdentifier("github-repository-search")
                        DesktopClearSearch(text: $search) { searching = true }
                    }.desktopInput(.search)
                    if !search.trimmed.isEmpty && !rows.contains(where: { $0.fullName.localizedCaseInsensitiveContains(search.trimmed) }) {
                        Text(selection == nil ? L10n.text("No results") :
                            ccText("No matches. Your selected repository is unchanged.", "没有匹配的仓库。已保留当前选择。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    DesktopPicker(L10n.text("Repository"), selection: Binding(get: { selection?.id ?? 0 }, set: { id in
                        draft.selectGitHubRepository(rows.first { $0.id == id })
                    }), options: [DesktopOption(0, L10n.text("None"))] + rows.map { DesktopOption($0.id, $0.fullName) })
                }
                if selection == nil, draft.value["githubRepository"] != nil {
                    Text(L10n.text("This repository or its access changed. Select it again and review permissions."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                } else if let selection {
                    let granted = Set(account.strings("scopes")).intersection(selection.raw.strings("scopes"))
                    Text(granted.isEmpty ? L10n.text("The account and installation have no permissions in common.") :
                            granted.sorted().map(GitHubPermissions.title).joined(separator:"\n"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }

    /// Search only the verified installation already in memory. Filtering or
    /// clearing the query must not drop a selection or reload the directory.
    static func filtered(_ rows: [GitHubRepositoryDirectory.Repository], search: String,
                         keeping selected: Int?) -> [GitHubRepositoryDirectory.Repository] {
        let query = search.trimmed
        guard !query.isEmpty else { return rows }
        return rows.filter { $0.id == selected || $0.fullName.localizedCaseInsensitiveContains(query) }
    }

    private func load() async {
        loading = true
        directory = nil
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let rows = try await GitHubRepositoryDirectory.load(client,account:account,revision:revision)
            try Task.checkCancellation()
            guard draft.value.text("connection") == account.fieldID else { return }
            directory = rows
            search = ""
            installation = rows.selection(draft.value,epoch:client.epoch)?.installation ?? 0
        } catch {
            if !Task.isCancelled { self.error = error as? GitHubRepositoryDirectory.Failure ?? .failed }
        }
    }
}

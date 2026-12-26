import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct GitHubRepositoryPickerTests {
    private let workspace = UUID()
    private let area = UUID()
    private let installation = UUID().uuidString
    private let connection = UUID().uuidString
    private let epoch = UUID()
    private var account: ComponentJSON {
        .object(["id":.string(connection),"entry":.string("repository"),"installation":.string(installation),
            "origin":.string(GitHubSignIn.origin),"declaration":.string("account"),"method":.string("oauth"),
            "scopes":.array([.string("pulls.read"),.string("checks.read")])])
    }
    private var item: ComponentJSON {
        .object(["id":.string(installation),"manifest":.object(["id":.string("github")]),
            "memberAreas":.array([.string(area.uuidString)]),"source":.string("github"),"official":.bool(true),
            "connectors":.object(["repository":.object(["connections":.array([.object([
                "id":.string("account"),"origin":.string(GitHubSignIn.origin)])])])])])
    }
    private var row: ComponentJSON {
        .object(["userID":.number(700),"appID":.number(101),"installationID":.number(240),
            "ownerID":.number(90),"repositoryID":.number(128),"owner":.string("sample"),"repo":.string("demo"),
            "scopes":.array([.string("checks.read"),.string("pulls.read"),.string("pulls.write")])])
    }
    private func response(_ rows: [ComponentJSON]) -> ComponentJSON {
        .object(["status":.string("ok"),"login":.string("person"),"userID":.number(700),"repositories":.array(rows)])
    }

    @Test func onlyCurrentAreaAndAccountCanLoadChoices() async throws {
        var calls = 0
        let client = ComponentClient(area:area) { input in
            if input["action"] == .string("catalog") {
                return .object(["revision":.number(8),"workspaceID":.string(workspace.uuidString),
                    "areaEnabled":.bool(true),"memberships":.bool(true),"installations":.array([item]),"connections":.array([account])])
            }
            calls += 1
            #expect(input["action"] == .string("githubRepositories") && input["entry"] == .string("repository"))
            #expect(input["area"] == .string(area.uuidString) && input["connection"] == .string(connection))
            #expect(input["workspaceID"] == .string(workspace.uuidString) && input["revision"] == .number(8))
            #expect(input["installation"] == .string(installation))
            #expect(input["hostCapabilities"] == HostCapability.advertisement && input.count == 8)
            let other = row.updating("repo", .string("web")).updating("repositoryID", .number(129))
            return response([row, other])
        }
        await client.refresh()
        let directory = try await GitHubRepositoryDirectory.load(client,account:account,revision:8)
        #expect(directory.rows.first?.fullName == "sample/demo")
        #expect(directory.rows.first?.installation == 240 && directory.login == "person")
        let matching = GitHubRepositoryPicker.filtered(directory.rows, search: " WEB ", keeping: nil)
        #expect(matching.map(\.id) == [129])
        let pinned = GitHubRepositoryPicker.filtered(directory.rows, search: "missing", keeping: 128)
        #expect(pinned.map(\.id) == [128])
        #expect(GitHubRepositoryPicker.filtered(directory.rows, search: "", keeping: 128) == directory.rows)
        #expect(calls == 1)
        let other = account.updating("id",.string(UUID().uuidString))
        await #expect(throws:GitHubRepositoryDirectory.Failure.conflict) {
            _ = try await GitHubRepositoryDirectory.load(client,account:other,revision:8)
        }
        client.invalidate()
        await #expect(throws:GitHubRepositoryDirectory.Failure.conflict) {
            _ = try await GitHubRepositoryDirectory.load(client,account:account,revision:8)
        }
        #expect(calls == 1)
    }

    @Test func rejectMixedSubjectsDuplicatedOrUnsafeRepositoryRows() throws {
        for changed in [row.updating("repo",.string("..")), row.updating("owner",.string("/attacker")),
                        row.updating("repositoryID",.number(9_007_199_254_740_992)),row.updating("userID",.number(33)),
                        row.updating("ownerID",nil),row.updating("installationID",.string("240")),
                        row.updating("scopes",.array([.string("repo")])),row.updating("extra",.bool(true))] {
            #expect(throws:GitHubRepositoryDirectory.Failure.failed) {
                _ = try GitHubRepositoryDirectory(response([changed]),connection:connection,epoch:epoch)
            }
        }
        #expect(throws:GitHubRepositoryDirectory.Failure.failed) {
            _ = try GitHubRepositoryDirectory(response([row,row]),connection:connection,epoch:epoch)
        }
        for failure: GitHubRepositoryDirectory.Failure in [.limit,.denied,.unavailable,.conflict,.failed] {
            #expect(throws:failure) {
                _ = try GitHubRepositoryDirectory(response([row]).updating("status",.string(failure.rawValue)),
                                                  connection:connection,epoch:epoch)
            }
        }
        let empty = try GitHubRepositoryDirectory(response([]),connection:connection,epoch:epoch)
        #expect(empty.rows.isEmpty)
    }

    @Test func freshSelectionResetsPriorApprovalsAndChecksBothPermissionSets() throws {
        let directory = try GitHubRepositoryDirectory(response([row]),connection:connection,epoch:epoch)
        let selection = try #require(directory.rows.first)
        let legacy = account.updating("declaration",nil).updating("method",nil).updating("scopes",nil)
        #expect(GitHubRepositoryDirectory.account(legacy,installation:installation))
        #expect(!GitHubRepositoryDirectory.account(account,installation:UUID().uuidString))
        var draft = BindingDraft(area:area,installation:installation,kind:"connector",
                                 entry:.object(["id":.string("repository")]))
        draft.selectGitHubAccount(connection)
        draft.selectGitHubRepository(selection)
        #expect(draft.value["githubRepository"] == row && draft.value.strings("resources") == ["sample/demo"])
        #expect(directory.selection(draft.value,epoch:epoch) == selection)
        #expect(directory.selection(draft.value,epoch:UUID()) == nil)
        #expect(directory.selection(draft.value.updating("resources",.array([.string("sample/other")])),epoch:epoch) == nil)
        let allowed = selection.allowed(account:account)
        #expect(allowed == ["open-pulls","pull-page","inspect","checks","comments"])
        for choices: Set<String> in [["open-pulls","pull-page"],["inspect","comments"],["inspect","checks"]] {
            #expect(GitHubRepositoryDirectory.valid(choices,allowed:allowed))
        }
        for choices: Set<String> in [[],["post"],["inspect"],["checks"],["open-pulls"]] {
            #expect(!GitHubRepositoryDirectory.valid(choices,allowed:allowed))
        }
        let write = account.updating("scopes",.array([.string("pulls.write")]))
        #expect(GitHubRepositoryDirectory.valid(["post"],allowed:selection.allowed(account:write)))
        let reduced = try #require(GitHubRepositoryDirectory.Repository(row.updating("scopes",.array([.string("pulls.read")]))))
        #expect(reduced.allowed(account:write).isEmpty)
        draft.value = draft.value.updating("eligible",.bool(true)).updating("operations",.array([.string("post")]))
        draft.selectGitHubAccount(UUID().uuidString)
        #expect(draft.value["githubRepository"] == nil && draft.value.strings("resources").isEmpty)
        #expect(!draft.value.flag("eligible") && draft.value.strings("operations").isEmpty)
    }
}

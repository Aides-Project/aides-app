import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentGitAccessTests {
    private var draft: BindingDraft {
        BindingDraft(area: UUID(), installation: "demo", kind: "connector", entry: .object(["id": .string("local")]))
    }

    @Test func repositoryRequiresOneAliasAndALocalFolder() {
        var row = draft
        row.value = row.value.updating("operations", .array([.string("summary")]))
        for name in ["", "   ", "/path", "..", "a\nb", "a\u{202e}b"] {
            row.repositoryAlias = name
            #expect(!row.canSaveRepository(selected:true, local:true))
        }
        row.repositoryAlias = "Studio 仓库"
        #expect(!row.canSaveRepository(selected:false, local:true))
        #expect(!row.canSaveRepository(selected:true, local:false))
        #expect(row.canSaveRepository(selected:true, local:true))
        row.value = row.value.updating("resources", .array([.string("A"), .string("B")]))
        #expect(!row.canSaveRepository(selected:true, local:true))
    }

    @Test func revokeAndReplaceDropAllGrants() {
        var row = draft
        row.repositoryAlias = "Project"
        row.value = row.value.updating("directoryName", .string("source")).updating("eligible",.bool(true))
            .updating("id", .string("grant")).updating("operations",.array([.string("review")]))
        #expect(row.canSaveRepository(selected:false, local:false))
        row.changeRepository(revoke:true)
        #expect(row.canSaveRepository(selected:false, local:false))
        #expect(!row.canSaveRepository(selected:true, local:true))
        #expect(row.value.items("operations").isEmpty && !row.value.flag("eligible") && row.repositoryAlias.isEmpty)
        row.changeRepository(revoke:false)
        row.repositoryAlias = "Another"
        #expect(!row.canSaveRepository(selected:true, local:true))
        row.value = row.value.updating("operations",.array([.string("review")]))
        #expect(row.canSaveRepository(selected:true, local:true))
    }

    @Test func distinctHostActionsAndLabels() throws {
        func op(_ name:String, _ profile:String) -> ComponentJSON {
            .object(["id":.string("other"),"resources":.array([.string("repository")]),
                     "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("command"),
                                          "profile":.object(["id":.string(profile)]),"action":.string(name)])])
        }
        let ops = GitPermission.allCases.map { op($0.rawValue,"git") }
        #expect(ops.compactMap { GitPermission($0) } == GitPermission.allCases)
        #expect(Set(ops.map(\.permissionLabel)).count == 7)
        #expect(GitPermission.repository(.object(["operations":.array(ops)])))
        #expect(!GitPermission.repository(.object(["operations":.array(ops + [op("stage","other")])])))
        #expect(GitPermission(op("push","git")) == nil)
        #expect(L10n.lookup("Stage selected files after review",language:.simplifiedChinese) == "核对后暂存所选文件")
        #expect(L10n.lookup("Commit staged files locally after review",language:.simplifiedChinese) == "核对后在本地提交暂存的文件")
    }
}

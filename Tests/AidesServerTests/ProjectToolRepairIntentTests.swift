import Foundation
import Testing
@testable import AidesServer

struct ProjectToolRepairIntentTests {
    @Test func correctionMustBeASeparateAffirmativeClause() throws {
        for text in ["Edit a.md to change one to 1. Run the authorized check.sh and fix any failures.",
                     "Edit a.md. Run the project check and correct failures.",
                     "修改 a.md，运行已授权的项目检查并修复失败项。",
                     "修改 a.md。运行测试并纠正失败项。"] {
            let directive = try #require(ProjectEditDirective.parse(text))
            #expect(directive.paths == ["a.md"])
            #expect(ProjectEditDirective.requestsRepair(text))
        }
        for text in ["Edit a.md. Run checks.", "Edit a.md to mention run checks and fix failures.",
                     "Edit a.md. Do not run checks and fix failures.",
                     "Edit a.md. Run checks and fix failures in b.md.",
                     "修改 a.md，运行项目检查。", "修改 a.md，运行项目检查并修复 b.md。",
                     "Edit a.md. Include ‘Run checks and fix failures.’"] {
            #expect(!ProjectEditDirective.requestsRepair(text))
        }
        for text in ["Run checks and fix any failures.", "运行项目检查并修复失败项。",
                     "Preview a.md. Run checks and fix failures.",
                     "不要修改 a.md，运行项目检查并修复失败项。"] {
            #expect(ProjectEditDirective.parse(text) == nil)
        }
    }
}

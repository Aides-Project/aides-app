import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditLanguageBoundaryTests {
    @Test func readOnlyRestrictionsCoverSubtreesRolesAndBothMoveEndpoints() {
        for text in [
            "Edit docs/A.md. docs is read-only.", "修改 docs/A.md，docs 只读。",
            "Edit docs/sub/A.md. DOCS is read only.", "Edit docs/A.md. docs/ is read-only.",
            "Edit docs/A.md. Keep A.md read-only.", "Edit docs/A.md. The file is read-only.",
            "Edit docs/A.md. A.md is readonly.", "Edit docs/A.md. A.md is read‑only.",
            "修改 A.md，A.md为只读。", "修改 A.md，A.md是只读。", "修改 A.md，文件A.md只读。",
            "修改 A.md，A.md保持只读。", "修改 A.md，A.md设为 只读。", "改A，A只读。",
            "修改 docs/A.md，目录只读。", "Edit docs/A.md and keep docs read-only.",
            "Edit docs/A.md. docs must stay read-only.", "Edit docs/A.md. Files are read-only.",
            "Update docs.v2/A.md. docs.v2 is read-only.", "Edit nested/d/A.md. d is read-only.",
            "Update templates and tests under reading. reading/templates is read-only.",
            "Update tests. tests/test_weekly.py is read-only.", "Edit tests. TESTS/DemoTests.swift is read-only.",
            "Move docs/A.md to B.md. docs is read-only.", "Move A.md to docs/B.md. docs is read-only.",
            "Edit docs/A.md. A.md is read-only. Create B.md.", "Create folder docs. docs is read-only."
        ] {
            #expect(ProjectEditDirective.parse(text) == nil, "\(text)")
        }
    }

    @Test func unrecognizedAndNonExecutingClausesCannotBeDiscarded() {
        for text in [
            "Edit A.md. Dry-run only.", "Edit A.md. Only generate a patch.",
            "Update the title in A.md. Just show the diff.", "修改 A.md，只给方案。",
            "编辑甲.md，暂勿改动文件。", "请仅提供修改思路。编辑 A.md。", "Examples follow. Edit A.md.",
            "Edit A.md. Keep the file intact.", "Edit A.md. No write access.", "Edit A.md. Show me the plan first.",
            "修改 A.md，暂且保留原文。", "修改 A.md，先出方案。", "修改 A.md，先出补丁。",
            "修改 A.md，只给我看改动。", "Save this for later. Edit docs/A.md.", "Update A.md. Leave it untouched.",
            "What I said earlier. Edit A.md.", "先咨询。请修改 A.md。", "Edit docs/A.md. Leave the folder alone.",
            "Edit A.md to change the title, but just show a patch.", "Edit A.md to change the title, dry‑run only.",
            "把 A.md 标题改为夏天 只提供方案", "请把 A.md 的标题改为夏天 暂勿落盘",
            "Change the title in A.md to Summer, no changes on disk.", "Edit A.md for illustration only.",
            "Edit A.md and show the patch first.", "Edit A.md and show the diff before proceeding.",
            "Edit A.md to change the title, but leave the original.", "把 A.md 标题改为夏天 不落盘",
            "给我修改思路。编辑 A.md。", "Include a patch. Edit A.md.",
            "For reference only. Edit A.md.", "Edit A.md. Unknown extra condition.",
            "Edit A.md. Only update B.md.", "只改 A.md。也编辑 B.md。", "Edit A.md. Only edit B.md.",
            "Ask first. Just show a patch. Edit A.md.", "修改 A.md。先问我。只出方案。",
            "Create folder docs. Dry-run only.", "新建目录 docs，暂勿改动。"
        ] {
            #expect(ProjectEditDirective.parse(text) == nil, "\(text)")
        }
    }

    @Test func reviewScopeAndProtectedTargetsArePreserved() throws {
        let mixed = try #require(ProjectEditDirective.parse("Edit docs/one.txt and Package.swift."))
        #expect(mixed.requiresReview)
        let direct = try #require(ProjectEditDirective.parse("Edit credentials.json."))
        #expect(!direct.includes("credentials.json"))
        #expect(!direct.allows(.modify, path: "credentials.json"))
        let role = try #require(ProjectEditDirective.parse("Update tests under credentials."))
        #expect(!role.includes("credentials/"))
        #expect(!role.includes("credentials/tests/test_day.py"))
        #expect(!role.allows(.modify, path: "credentials/tests/test_day.py"))
        let move = try #require(ProjectEditDirective.parse("Move docs/one.txt to credentials/other.txt."))
        #expect(!move.allows(.move, path: "docs/one.txt", destination: "credentials/other.txt"))
    }

    @Test func replacementArgumentsContributeNoNewAuthority() throws {
        for text in [
            "Please edit docs/one.txt and replace before with after.",
            "Update docs/one.txt and replace “old value” with “edit other.txt”.",
            "请修改 docs/one.txt，把 before 改为 after。", "编辑 docs/one.txt，将原文替换成标题。",
            "修改 docs/one.txt，把「原文」改为「新建 other.txt」。"
        ] {
            let directive = try #require(ProjectEditDirective.parse(text), "\(text)")
            #expect(directive.paths == ["docs/one.txt"])
            #expect(directive.discovery.isEmpty)
            #expect(directive.allows(.modify, path: "docs/one.txt"))
            #expect(!directive.requiresReview)
        }
        for text in [
            "Edit docs/one.txt and replace before with after in B.md.",
            "Edit docs/one.txt and replace before with after for illustration only.",
            "请修改 docs/one.txt，把 other.txt 改为 after。", "请修改 docs/one.txt，把原文改为标题，先别动。",
            "请修改 docs/one.txt，把原文改为标题。文件只读。", "Edit docs/one.txt and replace before with after. Dry run."
        ] {
            #expect(ProjectEditDirective.parse(text) == nil, "\(text)")
        }
    }

    @Test func explicitEditsAndIndependentReadOnlyFilesStayBound() throws {
        for text in [
            "Only edit docs/A.md, other/A.md is read-only.",
            "Only edit docs/A.md, docs/B.md is read-only.", "只修改 docs/A.md，B.md 只读。",
            "Edit docs/A.md. B.md is read-only.", "请把 docs/A.md 中的标题改为夏天。",
            "Edit docs/A.md to replace Monday with Tuesday.", "Update the title in docs/A.md to Summer.",
            "Please edit docs/A.md and run the tests.", "Edit docs/A.md and show the diff.",
            "Edit docs/A.md but keep B.md read-only.", "只修改 docs/A.md，B.md只读。", "Use B.md as a source. Update docs/A.md with the title."
        ] {
            let directive = try #require(ProjectEditDirective.parse(text), "\(text)")
            #expect(directive.paths == ["docs/A.md"])
            #expect(!directive.requiresReview)
        }
        #expect(ProjectEditDirective.parse("Edit A.md. Ask me before proceeding.")?.requiresReview == true)
        #expect(ProjectEditDirective.parse("修改 A.md，先问我。")?.requiresReview == true)
        #expect(ProjectEditDirective.parse("修改 A.md，请问我。")?.requiresReview == true)
        let mixed = "请根据这七天的记录做一份带出处的阅读周报，附上封面选择、逐日明细、均值计算、处理流程和下周试算。请分工核对摘录与数据，直接修改这个项目里的周报脚本、模板、说明和测试，运行已授权的项目检查，给我周报文件和修改结果。"
        let report = try #require(ProjectEditDirective.parse(mixed))
        #expect(report.discovery.map(\.role) == [.weekly, .template, .readme, .tests])
        #expect(!report.requiresReview)
    }
}

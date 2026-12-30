import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditLanguageTests {
    @Test func discussionQuotesAndPreviewCannotStartTools() async throws {
        try await checkOrdinaryProjectRequests([
            "建议文件修改：请修改 A.swift", "Suggest file changes: update A.swift",
            "如果改 A.swift 会怎样", "能改吗", "刚才改了哪些文件", "先拟个补丁，修改 A.swift",
            "请修改 A.swift，先别写", "只看方案。修改 A.swift", "请修改 A.swift，取消",
            "Can you edit A.swift?", "If we edit a file, update A.swift.",
            "Edit A.swift but don't save yet.", "Update A.swift. Show me first.",
            "Only show the patch. Edit A.swift.", "Preview an edit to A.swift.",
            "The message says “edit A.swift”", "这段话的意思是「修改 A.swift」",
            "> Edit A.swift", "```\nEdit A.swift\n```", "Edit A.swift. > delete B.md",
            "Edit ../A.swift", "Edit /tmp/A.swift", "Edit a//b.swift", "Edit a/./b.swift",
            "Update A.md and create /tmp/B.md", "Edit A.md, A.md is read-only", "Edit A.md, a.md is read-only",
            "Apply it.", "把刚才的修改写进去", "Now apply those changes to A.swift.",
            "Update A.md\u{202e}", "Update A.md, but only for discussion.",
            "This is an example. Update A.md.", "翻译以下内容。修改 A.md。",
            "Only discuss this. Update A.md.", "Update A.md without writing to disk.", "Update A.md. No writes."
        ])
    }

    @Test func onlyTheSealedActionDeterminesAccess() async throws {
        try await checkOrdinaryProjectRequests([
            "Only edit A.md, B.md is read-only", "只修改 A.md，B.md 只读",
            "Edit `A.md` to mention B.md", "请把 A.md 的标题改为“新建 B.md”",
            "Use B.md as a source. Update A.md with the title.",
            "Fix the title in A.md", "Change the title in A.md to Summer",
            "请在 A.md 中把标题改为夏天", "麻烦帮我编辑一下 A.md",
            "请继续修改当前版本的 A.md", "Now update the current version of A.md."
        ])
        let directive = ProjectEditDirective.files(.modify, ["A.md"])
        #expect(directive.paths == ["A.md"])
        #expect(directive.allows(.modify, path: "A.md"))
        #expect(!directive.includes("B.md"))
        #expect(!directive.allows(.delete, path: "A.md"))
        #expect(!directive.allows(.modify, path: "folder/A.md"))
        #expect(!directive.allows(.create, path: "A.md"))
    }

    @Test func actionPerFileAndStrictMovePair() throws {
        let parsed = ProjectEditDirective(changes: [
            .init(kind: .modify, name: "docs/A.md"), .init(kind: .create, name: "tests/B.swift"),
            .init(kind: .move, name: "a.txt", destination: "b.txt"), .init(kind: .delete, name: "old.md")
        ], requiresReview: true)
        #expect(parsed.requiresReview)
        #expect(parsed.allows(.create, path: "tests/B.swift"))
        #expect(!parsed.allows(.modify, path: "tests/B.swift"))
        #expect(parsed.allows(.delete, path: "old.md"))
        #expect(parsed.allows(.move, path: "a.txt", destination: "b.txt"))
        #expect(!parsed.allows(.move, path: "a.txt", destination: "tests/B.swift"))
        #expect(!parsed.allows(.move, path: "b.txt", destination: "a.txt"))
        #expect(!parsed.allows(.modify, path: "b.txt"))
        #expect(parsed.covers(parsed.paths))
        #expect(!parsed.covers(Array(parsed.paths.dropLast())))
    }

    @Test func continuationsNeverCreateANewGrant() async throws {
        try await checkOrdinaryProjectRequests([
            "Ask first. Edit A.swift.", "修改 A.swift，先问我", "请将刚才的方案应用到当前版本的 A.swift",
            "Now apply those changes to the current version of A.swift.",
            "把模板中的周报标题改成一周阅读手记，给测试补上零分钟的例子"
        ])
    }

    @Test func rolesDoNotAuthorizeNearMatchesOrAmbiguousIndividualFiles() throws {
        let request = ProjectEditDirective(discovery: [.init(role: .reportTemplate, directory: ""),
                                                      .init(role: .tests, directory: "")])
        #expect(request.includes("templates/report.md"))
        #expect(!request.includes("templates/unrelated.md"))
        #expect(request.includes("tests/test_weekly.py"))
        #expect(request.includes("Tests/WeeklyTests.swift"))
        #expect(!request.includes("latest.py"))
        #expect(!request.includes("contest.py"))
        #expect(!request.covers(["tests/test_weekly.py", "templates/report.md", "templates/weekly.md"]))
    }

    @Test func rolesStayInsideTheRequestedSubtreeAndExistingFileType() async throws {
        let baseline = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let requests = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: baseline.appending(path: "requests.json")))
        let files = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: baseline.appending(path: "edits.json")))
        let paths = files.compactMap { $0["path"] }
        try #require(requests.count == 2 && paths.count == 7)
        try await checkOrdinaryProjectRequests(Array(requests.values))
        let directive = ProjectEditDirective.readingBaseline
        #expect(directive.paths.isEmpty)
        #expect(directive.covers(paths))
        #expect(!directive.requiresReview)
        #expect(!directive.covers(paths.filter { !$0.contains("test_weekly") }))
        for path in paths {
            #expect(directive.includes(path))
            #expect(directive.allows(.modify, path: path))
            #expect(!directive.allows(.create, path: path))
            #expect(!directive.allows(.delete, path: path))
        }
        for dir in ["reading/", "reading/templates/", "reading/tests/"] {
            #expect(directive.includes(dir))
            #expect(!directive.allows(.modify, path: dir))
        }
        for other in ["check.sh", "week.csv", "notes.md", "reading/tests/secrets.md", "reading/private/",
                      "reading/weekly.py.bak", "private/README.md", "README.md", "other/tests/test_weekly.py"] {
            #expect(!directive.includes(other))
        }
    }
}

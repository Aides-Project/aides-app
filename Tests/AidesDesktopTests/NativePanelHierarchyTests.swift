import AidesCore
import Testing
@testable import AidesDesktop

struct NativePanelHierarchyTests {
    @Test func projectPaginationRequiresACurrentAdjacentNumber() throws {
        let fields = ComponentJSON.object(["page":.string("2"), "resource":.string("asana.1.2")])
        let result = ComponentJSON.object(["status":.string("partial"), "resource":.string("asana.1.2"), "next":.string("3")])
        func pages(_ response: ComponentJSON, action: String = "tasks") -> ProjectPanelPages? {
            ProjectPanelPages(profile: "asana", action: action, fields: fields, result: response)
        }
        let valid = try #require(pages(result))
        #expect(valid.previous == 1 && valid.current == 2 && valid.next == 3)
        #expect(pages(result, action: "create") == nil)
        #expect(pages(result.updating("resource", .string("asana.1.3"))) == nil)
        for failure in ["offline", "rateLimited", "timeout", "denied"] {
            #expect(pages(result.updating("status", .string(failure))) == nil)
        }
        for bad in ["cursor", "0", "1", "4", "03"] {
            #expect(pages(result.updating("next", .string(bad)))?.next == nil)
        }
        let last = ProjectPanelPages(profile: "asana", action: "tasks", fields: fields.updating("page", .string("10")),
                                     result: result.updating("next", .string("11")))
        #expect(last?.previous == 9 && last?.next == nil)
    }

    @Test func resourceHintsOnlyFlagInvalidEdits() {
        var target = VercelTarget(.object([:]))
        #expect(!target.invalid(\.team) && !target.invalid(\.project) && !target.invalid(\.domain))
        target.team = "team_A"
        target.project = "prj_B/example.com"
        #expect(!target.invalid(\.team) && target.invalid(\.project) && target.resource == nil)
        target.project = "prj_B"
        target.domain = "*.example.com"
        #expect(!target.invalid(\.project) && target.invalid(\.domain) && target.resource == nil)
        target.domain = "app.example.com"
        #expect(!target.invalid(\.domain) && target.resource == "team_A/prj_B/app.example.com")
    }

    @Test func jiraPreservesUserTextAndChecksSummary() throws {
        let issue = try #require(JiraFields.Issue(.object([
            "id":.string("45"), "key":.string("PROJ-4"), "title":.string("A · B"),
            "state":.string("Open"), "version":.string(String(repeating:"b", count:64))
        ])))
        #expect(issue.label.contains("A · B") && !issue.label.contains("45") && !issue.label.contains("Open"))
        #expect(JiraFields.validSummary("A · B"))
        for invalid in [" ", "one\ntwo", String(repeating: "x", count: 256)] {
            #expect(!JiraFields.validSummary(invalid))
        }
    }
}

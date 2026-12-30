import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct AgentToolPolicyTests {
    private let offer = AgentToolOffer(host: UUID(), account: "fixture", searchProvider: "Mwmbl", workspace: UUID())

    @Test(arguments: ["不要搜索，只打开 https://example.com/ 并说出标题。",
                      "Don't search, just open https://example.com/ and read its title."])
    func directOnly(_ text: String) throws {
        let access = AgentToolAccess(text, grant: .init(offer: offer, web: true, terminal: false), local: false)
        #expect(access.open && !access.search && !access.terminal)
        _ = try AgentHostAction(#"{"action":"open_url","url":"https://example.com/"}"#, access: access)
        let denied = try? AgentHostAction(#"{"action":"search_web","query":"test"}"#, access: access)
        #expect(denied == nil)
    }

    @Test func onlyFreshTerminalApprovalCanRaiseTheBudget() throws {
        let old = AgentToolGrant(offer: offer, web: true, terminal: true)
        let current = AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 2)
        let oldBytes = try JSONEncoder().encode(old)
        #expect(!String(decoding: oldBytes, as: UTF8.self).contains("terminalVersion"))
        let restored = try JSONDecoder().decode(AgentToolGrant.self, from: oldBytes)
        #expect(restored.maxSteps == 6 && current.maxSteps == 24)
        let first = AgentToolAccess("Build.", grant: restored, local: false)
        let next = AgentToolAccess("Build.", grant: current, local: false)
        let onlyWeb = AgentToolAccess("Do not use the terminal.", grant: current, local: false)
        #expect(first.stepLimit == 6 && next.stepLimit == 24)
        #expect(!onlyWeb.terminal && onlyWeb.stepLimit == 6)
        for grant in [AgentToolGrant(offer: offer, web: true, terminal: false, terminalVersion: 2),
                      AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 3)] {
            #expect(!AgentToolAccess("Build.", grant: grant, local: true).enabled)
        }
        // Parser-only. These strings are never passed to a child process.
        let longText = String(repeating: "sample ", count: 800)
        for raw in [#"{"action":"terminal_start","command":"\#(longText)"}"#,
                    #"{"action":"terminal_write","session":"T1","input":"\#(longText)"}"#] {
            let oldAction = try? AgentHostAction(raw, access: first)
            let parsed = try AgentHostAction(raw, access: next)
            #expect(oldAction == nil && parsed.value == longText)
        }
        let tooLong = String(repeating: "p", count: 16385)
        let invalid = try? AgentHostAction(#"{"action":"terminal_start","command":"\#(tooLong)"}"#, access: next)
        #expect(invalid == nil)
    }

    @Test func terminalControlSurfaceIsVersionedAndTyped() throws {
        let legacy = AgentToolAccess("Test.", grant: .init(offer: offer, web: true, terminal: true), local: true)
        let current = AgentToolAccess("Test.", grant: .init(offer: offer, web: true, terminal: true, terminalVersion: 2), local: true)
        let start = #"{"action":"terminal_start_in","directory":"/tmp/quoted $a","command":"pwd","rows":32,"columns":100}"#
        let size = #"{"action":"terminal_resize","session":"T1","columns":120,"rows":36}"#
        let page = #"{"action":"terminal_scrollback","session":"T1","offset":null}"#
        for text in [start, size, page] {
            let old = try? AgentHostAction(text, access: legacy)
            #expect(old == nil)
            _ = try AgentHostAction(text, access: current)
        }
        let action = try AgentHostAction(start, access: current)
        #expect(action.window?.directory == "/tmp/quoted $a")
        #expect(action.reviewValue?.contains("/tmp/quoted $a") == true)
        for bad in [start.replacing("/tmp", with: "~"), size.replacing("36", with: "0"),
                    size.replacing("120", with: "1001"), page.replacing("null", with: "-1"),
                    page.replacing("null", with: "false"), page.replacing("T1", with: "T0")] {
            let rejected = try? AgentHostAction(bad, access: current)
            #expect(rejected == nil)
        }
    }

    @Test func boundedReadWaitIsNotAGeneralTimeout() throws {
        let access = AgentToolAccess("Inspect.", grant: .init(offer: offer, web: false, terminal: true), local: false)
        for seconds in ["1", "5", "15", "30", "null"] {
            let raw = #"{"action":"terminal_read","session":"T1","waitSeconds":\#(seconds)}"#
            let action = try AgentHostAction(raw, access: access)
            #expect(action.waitSeconds == Int(seconds))
        }
        for invalid in ["0", "-1", "2", "1.0", "1e0", "true", "false", #""5""#, "60"] {
            let raw = #"{"action":"terminal_read","session":"T1","waitSeconds":\#(invalid)}"#
            let action = try? AgentHostAction(raw, access: access)
            #expect(action == nil)
        }
        let stop = #"{"action":"terminal_stop","session":"T1","waitSeconds":1}"#
        let action = try? AgentHostAction(stop, access: access)
        #expect(action == nil)
    }

    @Test func toolsNeverExpandAnExclusiveSelection() {
        var choice = TurnSelection(revision: 1)
        choice.agentTools = .init(offer: offer, web: true, terminal: true)
        #expect(choice.permitsAgentTools)
        #expect(!choice.compatibleWithMessageOnly)
        #expect(!choice.permitsSubagents(local: true))
        choice.lookup = true
        #expect(!choice.permitsAgentTools)
        choice.lookup = false
        choice.messageOnly = true
        #expect(!choice.permitsAgentTools)
        choice.messageOnly = nil
        choice.approved = [UUID()]
        #expect(!choice.permitsAgentTools)
    }

    @Test func explicitLocalAndNetworkControls() {
        let both = AgentToolGrant(offer: offer, web: true, terminal: true)
        let local = AgentToolAccess("只在这台 Mac 上列目录，不要传给云端。", grant: both, local: true)
        #expect(!local.open && !local.search && local.terminal)
        #expect(!AgentToolAccess("只在这台 Mac 上列目录，不要传给云端。", grant: both, local: false).enabled)
        for message in ["查这个名字，但不要联网。", "No internet access.", "请在离线环境下处理，不许上网。"] {
            #expect(!AgentToolAccess(message, grant: both, local: true).enabled)
        }
        let web = AgentToolAccess("网页搜一下这种错误，不要运行终端命令。", grant: both, local: false)
        #expect(web.search && web.open && !web.terminal)
    }

    @Test func restrictOnlyTheOperationInScope() {
        let both = AgentToolGrant(offer: offer, web: true, terminal: true)
        let separated = AgentToolAccess("分别搜索两个项目，分别打开文档，再用终端看本机版本。", grant: both, local: false)
        #expect(separated.open && separated.search && separated.terminal)
        let anonymous = AgentToolAccess("Compare options without logging in and open the public guide.", grant: both, local: false)
        #expect(anonymous.open)
        let open = AgentToolAccess("禁止搜索只打开 https://example.org/", grant: both, local: false)
        #expect(open.open && !open.search)
        let search = AgentToolAccess("只搜索不打开", grant: both, local: false)
        #expect(search.search && !search.open)
        let none = AgentToolAccess("请特别注意，别搜索也别打开网页，不要运行终端。", grant: both, local: false)
        #expect(!none.enabled)
    }

    @Test func strictOperations() {
        let access = AgentToolAccess("Inspect.", grant: .init(offer: offer, web: true, terminal: true), local: false)
        for json in [
            #"{"action":"terminal_start","command":"date","command":"echo"}"#,
            #"{"action":"terminal_start","command":"echo","web":true}"#,
            #"{"action":"terminal_write","session":"other","input":"x"}"#,
            #"{"action":"open_url","url":"https://example.com/","offset":-1}"#,
            #"{"action":"open_url","url":"http://example.com/"}"#,
            #"{"action":"open_url","url":"https://localhost/"}"#,
            #"{"action":"open_url","url":"https://example.org/?access_token=demo"}"#,
            #"{"action":"open_url","url":"https://127.0.0.1/"}"#,
            #"{"action":"open_url","url":"https://name@example.org/"}"#,
            #"{"action":"search_web","query":"a"} {"action":"search_web","query":"b"}"#
        ] {
            let parsed = try? AgentHostAction(json, access: access)
            #expect(parsed == nil)
        }
    }
}

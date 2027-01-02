import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct AgentToolPolicyTests {
    private let offer = AgentToolOffer(host: UUID(), account: "fixture", searchProvider: "Mwmbl", workspace: UUID())

    @Test(arguments: [true, false])
    func oneGrantBoundsBothWebActions(_ web: Bool) throws {
        let grant = AgentToolGrant(offer: offer, web: web, terminal: !web)
        let access = try #require(AgentToolAccess(grant: grant))
        let open = try? AgentHostAction(#"{"action":"open_url","url":"https://example.com/"}"#, access: access)
        let search = try? AgentHostAction(#"{"action":"search_web","query":"test"}"#, access: access)
        let start = try? AgentHostAction(#"{"action":"terminal_start","command":"fixture"}"#, access: access)
        #expect((open != nil) == web)
        #expect((search != nil) == web)
        #expect((start != nil) == !web)
    }

    @Test func terminalProtocolAndTurnBudgetAreIndependent() throws {
        let old = AgentToolGrant(offer: offer, web: true, terminal: true)
        let current = AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 2)
        let oldBytes = try JSONEncoder().encode(old)
        #expect(!String(decoding: oldBytes, as: UTF8.self).contains("terminalVersion"))
        let restored = try JSONDecoder().decode(AgentToolGrant.self, from: oldBytes)
        #expect(restored.maxSteps == nil && current.maxSteps == nil)
        for grant in [old, current] {
            var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
            var prior = try #require(data["offer"] as? [String: Any])
            prior["version"] = 3
            data["offer"] = prior
            let legacy = try JSONDecoder().decode(AgentToolGrant.self, from: JSONSerialization.data(withJSONObject: data))
            #expect(legacy.maxSteps == (grant.terminalVersion == nil ? 6 : 24))
            #expect(AgentToolAccess(grant: legacy) == nil)
        }
        let first = try #require(AgentToolAccess(grant: restored))
        let next = try #require(AgentToolAccess(grant: current))
        let onlyWeb = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: false)))
        #expect(first.stepLimit == nil && next.stepLimit == nil)
        #expect(!onlyWeb.terminal && onlyWeb.stepLimit == nil)
        for grant in [AgentToolGrant(offer: offer, web: false, terminal: false),
                      AgentToolGrant(offer: offer, web: true, terminal: false, terminalVersion: 2),
                      AgentToolGrant(offer: offer, web: true, terminal: true, terminalVersion: 3)] {
            #expect(AgentToolAccess(grant: grant) == nil)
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
        let legacy = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: true)))
        let current = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: true, terminalVersion: 2)))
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

    @Test func readWaitIsAnExactObservationDuration() throws {
        let access = try #require(AgentToolAccess(grant: .init(offer: offer, web: false, terminal: true)))
        for seconds in ["0", "1", "2", "5", "15", "30", "60", "1801", "9007199254740991", "null"] {
            let raw = #"{"action":"terminal_read","session":"T1","waitSeconds":\#(seconds)}"#
            let action = try AgentHostAction(raw, access: access)
            #expect(action.waitSeconds == Int(seconds))
        }
        for invalid in ["-1", "1.0", "1e0", "true", "false", #""5""#, "9007199254740992", "9007199254740993"] {
            let raw = #"{"action":"terminal_read","session":"T1","waitSeconds":\#(invalid)}"#
            let action = try? AgentHostAction(raw, access: access)
            #expect(action == nil)
        }
        let stop = #"{"action":"terminal_stop","session":"T1","waitSeconds":1}"#
        let action = try? AgentHostAction(stop, access: access)
        #expect(action == nil)
    }

    @Test func waitingDoesNotCreateANewLaunchIdentityOrBroadenAnOldGrant() throws {
        let current = try #require(AgentToolAccess(ordinary: offer))
        let prior = try #require(AgentToolAccess(grant: .init(offer: offer, web: false, terminal: true)))
        let web = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: false)))
        for raw in [#"{"action":"terminal_start","command":"pwd"}"#,
                    #"{"action":"terminal_start_in","command":"pwd","directory":"/tmp","columns":80,"rows":24}"#] {
            let key = try AgentHostAction(raw, access: current).fingerprint()
            let waiting = raw.dropLast() + #","waitSeconds":45,"waitForExit":true}"#
            let observation = try AgentHostAction(String(waiting), access: current)
            #expect(try observation.fingerprint() == key)
            #expect(observation.waitForExit == true)
            #expect((try? AgentHostAction(String(waiting), access: prior)) == nil)
            #expect((try? AgentHostAction(String(waiting), access: web)) == nil)
            for wait in ["0", "2", "59", "3601", "null"] {
                let timed = raw.dropLast() + #","waitSeconds":\#(wait)}"#
                let action = try AgentHostAction(String(timed), access: current)
                #expect(try action.fingerprint() == key)
                #expect(action.waitSeconds == Int(wait))
                #expect((try? AgentHostAction(String(timed), access: prior)) == nil)
                #expect((try? AgentHostAction(String(timed), access: web)) == nil)
            }
        }
        for invalid in [
            #"{"action":"terminal_write","session":"T1","input":"line","waitSeconds":0}"#,
            #"{"action":"terminal_resize","session":"T1","columns":90,"rows":22,"waitSeconds":5}"#,
            #"{"action":"terminal_start","command":"pwd","waitSeconds":1,"waitSeconds":2}"#,
            #"{"action":"terminal_start","command":"pwd","waitSeconds":true}"#,
            #"{"action":"terminal_start_in","columns":80,"rows":24,"command":"pwd","waitSeconds":1}"#
        ] {
            #expect((try? AgentHostAction(invalid, access: current)) == nil)
        }
    }

    @Test func exitWaitRequiresAPositiveDeadlineAndAnUnambiguousFrame() throws {
        let current = try #require(AgentToolAccess(ordinary: offer))
        let old = try #require(AgentToolAccess(grant: .init(offer: offer, web: false, terminal: true)))
        let request = #"{"action":"terminal_read","session":"T1","waitSeconds":45,"waitForExit":true}"#
        #expect((try? AgentHostAction(request, access: old)) == nil)
        let observe = try AgentHostAction(request, access: current)
        let wake = try AgentHostAction(request.replacing("true", with: "false"), access: current)
        let interactive = try wake.fingerprint()
        #expect(try observe.fingerprint() != interactive)
        for invalid in [
            request.replacing("45", with: "0"), request.replacing("45", with: "null"),
            request.replacing("true", with: "1"), request.replacing("true", with: "null"),
            request.replacing("true", with: #""true""#),
            request.replacing("true", with: #"false,"waitForExit":true"#),
            request.replacing("true", with: #"true,"other":true"#),
            request + request,
            #"{"action":"terminal_start","command":"pwd","waitForExit":true}"#,
            #"{"action":"terminal_write","session":"T1","input":"a","waitForExit":false}"#,
            #"{"action":"terminal_stop","session":"T1","waitForExit":false}"#,
            #"{"action":"terminal_resize","session":"T1","columns":80,"rows":32,"waitForExit":true}"#,
            #"{"action":"terminal_scrollback","session":"T1","offset":0,"waitForExit":true}"#
        ] {
            #expect((try? AgentHostAction(invalid, access: current)) == nil)
        }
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

    @Test func toolSelectionIsFrozenForTheAttempt() throws {
        var grant = AgentToolGrant(offer: offer, web: true, terminal: false)
        let access = try #require(AgentToolAccess(grant: grant))
        grant.terminal = true
        grant.web = false
        #expect(access.web && !access.terminal)
        let changed = try #require(AgentToolAccess(grant: grant))
        #expect(!changed.web && changed.terminal)
        let wrong = try? AgentHostAction(#"{"action":"terminal_start","command":"fixture"}"#, access: access)
        #expect(wrong == nil)
    }

    @Test func strictOperations() throws {
        let access = try #require(AgentToolAccess(grant: .init(offer: offer, web: true, terminal: true)))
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

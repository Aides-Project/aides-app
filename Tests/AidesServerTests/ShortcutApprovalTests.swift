import AidesCore
import Testing
@testable import AidesServer

struct ShortcutApprovalTests {
    @Test func everyRunRequiresAnExplicitOutboundDecision() throws {
        let profile = "apple.shortcuts"
        let run = try #require(AppleRoute.resolve(profile: profile, operation: "run"))
        #expect(run.requiresApproval)
        #expect(run.callers == ["view"])
        #expect(run.effects == ["execute", "outbound"])
        let op = ComponentJSON.object(["effects": .array(run.effects.map(ComponentJSON.string))])
        for readOnly in [true, false] {
            #expect(ComponentInvocation.needsApproval(op, payload: .object(["readOnly": .bool(readOnly)])))
        }
        let warning = try #require(AppleHost.impact(run, input: .object(["text": .string("untrusted input")])))
        #expect(warning.contains("cannot verify") && warning.contains("send data externally"))
        #expect(warning.contains("change files") && warning.contains("before approving this run"))
        #expect(!warning.contains("untrusted input"))
        let inspect = try #require(AppleRoute.resolve(profile: profile, operation: "inspect"))
        #expect(!inspect.requiresApproval)
        #expect(AppleHost.impact(inspect, input: .object([:])) == nil)
    }
}

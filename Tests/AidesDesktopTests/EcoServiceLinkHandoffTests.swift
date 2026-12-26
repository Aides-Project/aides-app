import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoServiceLinkHandoffTests {
    @Test func confirmedTargetAndSessionAreCheckedAgainAfterNetwork() async throws {
        let operation: ComponentJSON = .object(["id":.string("join"), "execution":.object([
            "adapter":.string("host"), "version":.number(1), "profile":.object(["id":.string("zoom")]),
            "capability":.string("service"), "action":.string("read")])])
        let result: ComponentJSON = .object(["id":.string("123456789"), "link":.string("https://zoom.us/j/123456789")])
        let approval = UUID().uuidString
        let links = try #require(ServiceLinks(operation: operation, result: result))
        let original = try #require(links.destinations.first)
        let other = try #require(ComponentDestination("https://zoom.us/j/123456780"))
        var opened = [URL]()
        var calls = 0
        var valid = true
        func confirm(_ target: ComponentDestination, mode: String) async throws -> Bool {
            try await ServiceLinkHandoff.confirm(target, approved: links, approval: approval, active: { valid },
                authorize: { request in
                    calls += 1
                    #expect(request["approval"] == .string(approval))
                    #expect(request["digest"] == .string(original.serviceLinkDigest))
                    #expect(request.objectValue?.count == 2)
                    if mode == "disconnect" { valid = false }
                    if mode == "delay" { try await Task.sleep(for:.milliseconds(5)) }
                    return .object(["serviceLink": mode == "stale" ? .null : request,
                                    "milliseconds": .number(mode == "delay" ? 1 : mode == "expired" ? 0 : 5000)])
                }, open: { opened.append($0); return true })
        }
        #expect(try await !confirm(other, mode:"ok"))
        #expect(calls == 0)
        for mode in ["stale", "expired", "delay", "disconnect"] {
            #expect(try await !confirm(original, mode:mode))
        }
        #expect(try await !confirm(original, mode:"ok"))
        #expect(calls == 4)
        #expect(opened.isEmpty)
        valid = true
        #expect(try await confirm(original, mode:"ok"))
        #expect(opened == [original.url])
    }

    @Test func privateLinksNeverBecomeDeclarativeParameters() {
        let row: ComponentJSON = .object(["link":.string("https://www.canva.com/d/abc"),"candidate":.string("choice")])
        let visible = ComponentServiceLinks.pageOutput(row.updating("items", .array([row])))
        #expect(visible["link"] == nil)
        #expect(visible.items("items").first?["link"] == nil)
        #expect(visible.items("items").first?["candidate"] == .string("choice"))
        let steal = ComponentJSON.object(["input":.object(["body":.string("$result.link")])])
        #expect(!ComponentActionForm.ready(steal, result:visible))
    }
}

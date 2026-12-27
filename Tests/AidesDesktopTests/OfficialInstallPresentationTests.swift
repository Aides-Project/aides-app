import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct OfficialInstallPresentationTests {
    @Test func separatesActionsFromDestinationsAndDeduplicatesWithoutChangingScope() {
        let operation = ComponentJSON.object([
            "connector": .string("art"), "operation": .string("lookup"),
            "effects": .array([.string("read"), .string("outbound")]),
            "destination": .string("https://museum.example"), "connection": .string("museum-login")
        ])
        let impact = ComponentImpact([
            operation, operation.updating("operation", .string("search")),
            operation.updating("destination", .string("https://images.example")),
            .object(["effects": .array([.string("create"), .string("delete"), .string("read")])]),
            .object(["effects": .array([.string("execute")]), "program": .string("/bin/ls")])
        ])
        #expect(impact.dataActions == ComponentImpact.labels(["read", "create", "delete"]))
        #expect(impact.outboundTargets == ["https://museum.example", "https://images.example"])
        #expect(impact.executionTargets == ["/bin/ls"])
        #expect(impact.sensitive.contains("museum-login"))
    }

    @Test func aPureSkillAndReadOnlyOperationsDoNotImplyWriteOrSend() {
        for impact in [ComponentImpact([]), ComponentImpact([.object(["effects": .array([.string("read")])])])] {
            #expect(impact.sensitive.isEmpty)
            #expect(impact.outboundTargets.isEmpty)
            #expect(impact.executionTargets.isEmpty)
        }
    }

    #if DEBUG
    @Test func anIdentifiedTargetNeverMasksOtherUndeclaredTargetsInEitherLanguage() throws {
        let suite = "aides.install.review." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: defaults)
        DesktopLocalization.$shared.withValue(local) {
            let impact = ComponentImpact([
                .object(["effects": .array([.string("outbound")]), "destination": .string("https://museum.example")]),
                .object(["effects": .array([.string("outbound")]), "connection": .string("internal-id")]),
                .object(["effects": .array([.string("delete"), .string("execute")]), "adapter": .string("host")])
            ])
            local.language = .english
            #expect(impact.dataActions == ["Delete"])
            #expect(impact.outboundTargets == ["https://museum.example", "Some destinations aren't listed. Check before sending."])
            #expect(impact.executionTargets.count == 1)
            let english = impact.executionTargets
            local.language = .simplifiedChinese
            #expect(impact.dataActions == ["删除"])
            #expect(impact.outboundTargets == ["https://museum.example", "部分外发目标未列出，请在发送前核对。"])
            #expect(impact.executionTargets != english)
            #expect(impact.executionTargets.first?.contains("程序") == true)
        }
    }
    #endif
}

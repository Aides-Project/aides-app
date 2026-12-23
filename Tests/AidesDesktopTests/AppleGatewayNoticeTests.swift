#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct AppleGatewayNoticeTests {
    @Test func pageRequestsPinWorkspaceAndProjectAndShowActualExecutor() async throws {
        let workspace = UUID(), area = UUID(), project = UUID(), executor = UUID(), origin = UUID()
        let binding = ComponentJSON.object(["id":.string(UUID().uuidString), "installation":.string("test"),
            "entry":.string("panel"),"kind":.string("view"), "enabled":.bool(true), "version":.number(1),
            "area":.string(area.uuidString),"projects":.array([.string(project.uuidString)])])
        let installation = ComponentJSON.object(["id":.string("test"),"hostRequirements":.object(["apple":.number(1)])])
        let client = ComponentClient(area:area,project:project) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                    "installations":.array([installation]),"hostCapabilities":HostCapability.advertisement,
                    "bindings":.array([binding])])
            }
            #expect(payload["workspaceID"] == .string(workspace.uuidString))
            #expect(payload["project"] == .string(project.uuidString))
            return .object(["originDevice":.string(origin.uuidString),"executionDevice":.string(executor.uuidString)])
        }
        await client.refresh()
        for action in ["invoke","approve"] {
            let result = try await client.pageRequest(action,binding:binding)
            #expect(DecisionDevices(result).origin == origin)
            #expect(DecisionDevices(result).executor == executor)
        }
    }

    @Test func distinctFailuresAndLocalizedPickupUseTheSameDisplayPath() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        DesktopLocalization.$shared.withValue(localization) {
            let failures = ["partial","unknown","timeout","cancelled","offline","locked","headless","conflict"]
            let messages = failures.map { code in
                let value = ComponentJSON.object(["appleFailure":.string(code),"status":.string("failed")])
                localization.language = .english
                let en = value.appleGatewayNotice
                #expect(value.pickupNotice == en)
                localization.language = .simplifiedChinese
                #expect(value.pickupNotice != en)
                return en
            }
            #expect(Set(messages).count == failures.count)
            #expect(ComponentJSON.object(["appleFailure":.string("untrusted")]).appleGatewayNotice == nil)
        }
    }
}
#endif

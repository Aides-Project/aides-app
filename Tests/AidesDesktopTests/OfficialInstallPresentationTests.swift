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

extension OfficialInstallPresentationTests {
    @Test func updateHeaderOnlyShowsTheVersionOfTheSelectedInstance() throws {
        let device = UUID(), instance = UUID(), generation = UUID()
        let entry = ComponentJSON.object([
            "id": .string("art"), "version": .string("1.1.0"),
            "repository": .string("Aides-Project/comp-art"), "ownerID": .number(368857922),
            "repositoryID": .number(72), "digest": .string(String(repeating: "a", count: 64))
        ])
        let previous = entry.updating("id", .string(instance.uuidString))
            .updating("generation", .string(generation.uuidString))
            .updating("manifest", entry.updating("version", .string("1.0.0")))
            .updating("source", .string("github")).updating("official", .bool(true))
        let selection = ComponentJSON.object([
            "installation": .string(instance.uuidString), "generation": .string(generation.uuidString),
            "status": .string("available")
        ])
        let index = ComponentJSON.object([
            "entries": .array([entry]), "catalogRevision": .number(2), "revision": .number(3),
            "schemaVersion": .number(1), "registryVersion": .number(2),
            "deviceID": .string(device.uuidString), "workspaceID": .string(UUID().uuidString),
            "cached": .bool(false), "selections": .object(["art": selection])
        ])
        func review(_ projection: ComponentJSON) throws -> OfficialReview {
            try OfficialReview(index: projection, target: .init(id: "art"), device: device,
                               installations: [previous], revision: 3)
        }
        let update = try review(index)
        #expect(update.versionSummary(installations: [previous]) == "1.0.0 → 1.1.0")
        let other = previous.updating("id", .string(UUID().uuidString))
        #expect(update.versionSummary(installations: [other]) == "1.1.0")
        #expect(update.confirmLabel == L10n.text("Update"))
        let offline = try review(index.updating("cached", .bool(true)))
        #expect(offline.request == nil)
        #expect(offline.versionSummary(installations: [previous]) == "1.1.0")
        #expect(!offline.statusLabel.contains("·"))
        #expect(update.request?["catalogEntry"] == entry)
    }
}

extension OfficialInstallPresentationTests {
    @Test func successfulInstallationOffersSetupWithoutGrantingAccessOrShowingCancel() {
        for canManage in [false, true] {
            let first = OfficialSetupStep(newInstallation: true, canManage: canManage)
            #expect(first == .enable)
            #expect(first.title == ccText("Enable in an Area", "在领域中启用"))
            #expect(first.dismissTitle == ccText("Set up later", "稍后设置"))
            let existing = OfficialSetupStep(newInstallation: false, canManage: canManage)
            #expect(existing == (canManage ? .manage : .enable))
            #expect(existing.dismissTitle != L10n.text("Cancel"))
        }
    }
}

extension OfficialInstallPresentationTests {
    @Test func expansionIsComparedPerOperationAndNeverRevealsPriorURLs() throws {
        let old = ComponentJSON.object([
            "id": .string("find"), "effects": .array([.string("read")]),
            "execution": .object(["adapter": .string("http"), "url": .string("https://museum.example/private")])
        ])
        let erase = old.updating("id", .string("erase")).updating("effects", .array([.string("delete")]))
        let previous = ComponentJSON.object(["connectors": .object(["art": .object(["operations": .array([old, erase])])])])
        let proposed = ComponentJSON.object([
            "connector": .string("art"), "operation": .string("find"),
            "effects": .array([.string("read"), .string("delete"), .string("outbound")]),
            "destination": .string("https://other.example"), "resources": .array([.string("documents")])
        ])
        let changes = try #require(OfficialCapabilityChanges(installed: previous, proposed: [proposed]))
        #expect(changes.expandedAccess == ["delete", "destination", "outbound", "resources"])
        #expect(changes.removed == ["art.erase"])
        #expect(!changes.expandedLabels.joined().contains("/private"))
        #expect(ComponentImpact([proposed]).resourceNames == [ccText("Documents", "文档")])
    }
}

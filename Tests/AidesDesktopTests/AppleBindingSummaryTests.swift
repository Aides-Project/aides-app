import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleBindingSummaryTests {
    @Test func pageUsesTheFrozenAppleResourceAndExecutorInsteadOfTheWorkspaceHost() throws {
        let id = UUID(), device = UUID(), area = UUID(), installation = UUID()
        let connector = ComponentJSON.object([
            "id": .string(id.uuidString), "version": .number(3), "kind": .string("connector"),
            "enabled": .bool(true), "installation": .string(installation.uuidString), "area": .string(area.uuidString),
            "resources": .array([.string("apple")]), "name": .string("Workspace host"),
            "apple": .object(["profile": .string("apple.calendar"), "label": .string("Office · Meetings"),
                              "device": .string(device.uuidString), "revision": .number(3)])
        ])
        let page = ComponentJSON.object([
            "connector": .string(id.uuidString), "connectorVersion": .number(3), "enabled": .bool(true),
            "area": .string(area.uuidString), "installation": .string(installation.uuidString)
        ])
        let summary = try #require(AppleBindingSummary.label(connector, page: page) { $0 == device ? "Laptop" : nil })
        #expect(summary.contains("Office · Meetings") && summary.contains("Laptop") && !summary.contains("Workspace host"))
        let stale = page.updating("connectorVersion", .number(2))
        #expect(AppleBindingSummary.label(connector, page: stale) { _ in "Laptop" } == L10n.text("Review required"))
        #expect(AppleBindingSummary.label(connector, page: page, deviceName: nil) == L10n.text("Device no longer paired"))
        #expect(AppleBindingSummary.label(connector.updating("apple", nil), page: page, deviceName: nil) == nil)
    }
}

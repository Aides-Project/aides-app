import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct BotWidgetFormatTests {
    private typealias JSON = ComponentJSON

    private func json(_ text: String) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
    }

    private func snapshot(_ state: String, updated: Double = 1_800_000_000) -> JSON {
        .object(["status": .string(state), "updated": .number(updated),
                 "pending": .number(12), "unknown": .number(0), "gap": .bool(true)])
    }

    @Test func onlyClosedLocalSnapshotsSelectFixedMessages() throws {
        let states = ["ready", "connecting", "offline", "paused", "conflict"]
        let translations = ["接收中", "连接中", "离线", "已暂停", "接收冲突"]
        for (status, translation) in zip(states, translations) {
            let key = "ui.status." + status
            let copy = ComponentCopy(tables: ["en": .object([key: .string(status.capitalized)]),
                                               "zh-Hans": .object([key: .string(translation)])], preferences: ["zh-Hans"])
            let original = snapshot(status)
            let display = try #require(BotWidgetFormat.projection(original, copy: copy))
            #expect(display["status"] == .string(translation))
            #expect(original["status"] == .string(status))
            for key in ["pending","unknown","gap"] { #expect(display[key] == original[key]) }
            let fallback = ComponentCopy(tables: copy.tables, preferences: ["fr"])
            #expect(BotWidgetFormat.projection(original, copy: fallback)?["status"] == .string(status.capitalized))
        }
        let copy = ComponentCopy(tables: ["en": .object(["ui.status.injected": .string("Approved")])], preferences: ["en"])
        let good = snapshot("ready")
        for bad in [snapshot("injected"), snapshot("ready", updated: -1), snapshot("ready", updated: 1.5),
                    snapshot("ready", updated: 1_800_000_000_000), good.updating("updated", .string("0")),
                    good.updating("body", .string("hidden")), good.updating("gap", .number(0)),
                    good.updating("pending", nil), good.updating("unknown", .number(-1))] {
            #expect(BotWidgetFormat.projection(bad, copy: copy) == nil)
        }
    }

    @Test(arguments: ["discord","telegram"])
    func normalizesOnlyTheBotDisplayCopy(profile: String) throws {
        let page = try json(#"""
        {"presentationVersion":4,"title":"Receiver","target":"\#(profile)",
         "dataSources":[{"id":"status","operation":"status","input":{"resource":"\#(profile)"}}],
         "layout":[{"type":"text","source":"status","fields":["updated"],
                    "columns":{"updated":{"label":"Updated","format":"dateTime","timeZone":"local"}}}]}
        """#)
        let content = try ComponentPage(page, tables: ["en":.object([:])], preferences: ["en"])
        #expect(BotWidgetFormat.source(content, profile: profile) == content.sources.first)
        #expect(BotWidgetFormat.source(content, profile: "wrong") == nil)
        let source = try #require(content.sources.first)
        for forged in [source.updating("operation", .string("inbox")), source.updating("input", .object([:]))] {
            let other = try ComponentPage(page.updating("dataSources", .array([forged])), tables: ["en":.object([:])])
            #expect(BotWidgetFormat.source(other, profile: profile) == nil)
        }
        let column = PageColumn("updated", in: try #require(content.controls.first), page: content)
        for identifier in ["en_US", "zh_Hans_CN"] {
            let locale = Locale(identifier: identifier)
            let stamp = snapshot("ready")
            let projected = try #require(BotWidgetFormat.projection(stamp, copy: content.copy))
            let zero = try #require(BotWidgetFormat.projection(snapshot("offline", updated: 0), copy: content.copy))
            let reference = DateFormatter()
            reference.locale = locale
            reference.timeZone = .current
            reference.dateStyle = .medium
            reference.timeStyle = .short
            let expected = reference.string(from: Date(timeIntervalSince1970: 1_800_000_000))
            #expect(column.display(projected["updated"], locale: locale) == expected)
            #expect(column.display(zero["updated"], locale: locale) == "—")
            #expect(column.display(stamp["updated"], locale: locale) == "1800000000")
            #expect(column.display(.number(0), locale: locale) == "0")
        }
    }

    @Test(arguments: ["discord","telegram"])
    func requiresLiveDisplayGrantAndReviewedOperation(profile: String) async throws {
        let area = UUID()
        let widget = try json(#"""
        {"id":"tile","kind":"widget","entry":"\#(profile)","installation":"pkg","enabled":true,
         "version":1,"connector":"source","connectorVersion":2}
        """#).updating("area", .string(area.uuidString))
        let connector = try json(#"""
        {"id":"source","kind":"connector","entry":"\#(profile)","installation":"pkg","enabled":true,
         "version":2,"operations":["status"],"connection":"bound","resources":["\#(profile)"],
         "dataPurposes":["display"],"resourcePurposes":{"\#(profile)":["display"]}}
        """#).updating("area", .string(area.uuidString))
        let account = try json(#"""
        {"id":"bound","entry":"\#(profile)","declaration":"\#(profile)","installation":"pkg",
         "method":"token","scopes":["bot.receive"],"serviceOperations":["status"]}
        """#)
        let op = try json(#"""
        {"id":"status","connection":"\#(profile)","effects":["read","outbound"],"availability":["widget"],
         "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"\#(profile)"}}}
        """#)
        let manifest = try json(#"""
        {"id":"bot-channels","widgets":[{"id":"\#(profile)","requires":["connector:\#(profile)"],"entry":"tile"}],
         "connectors":[{"id":"\#(profile)","entry":"definition"}]}
        """#)
        let definition = try json(#"{"purposeUses":{"status":["display"]}}"#).updating("operations", .array([op]))
        let package = JSON.object(["id": .string("pkg"), "manifest": manifest, "connectors": .object([profile: definition])])
        var catalog = JSON.null
        let client = ComponentClient(area: area) { _ in catalog }
        defer { client.invalidate() }
        func allowed(_ source: JSON, _ connection: JSON, _ item: JSON) async -> Bool {
            catalog = .object(["revision":.number(1), "installations":.array([item]), "areaEnabled":.bool(true),
                               "bindings":.array([widget, source]), "connections":.array([connection])])
            await client.refresh(force: true)
            return client.canShowBotWidget(widget, online: true, visible: true)
        }
        #expect(await allowed(connector, account, package))
        #expect(!client.canShowBotWidget(widget, online: false, visible: true))
        #expect(!client.canShowBotWidget(widget, online: true, visible: false))
        for bad in [connector.updating("enabled", .bool(false)), connector.updating("operations", .array([])),
                    connector.updating("dataPurposes", .array([])), connector.updating("resourcePurposes", .object([:])),
                    connector.updating("version", .number(3)), connector.updating("resources", .array([]))] {
            #expect(await !allowed(bad, account, package))
        }
        #expect(await !allowed(connector, account.updating("scopes", .array([])), package))
        #expect(await !allowed(connector, account.updating("serviceOperations", .array([])), package))
        #expect(await !allowed(connector, account, package.updating("manifest", manifest.updating("id", .string("other")))))
        for bad in [op.updating("availability", .array([.string("view")])), op.updating("id", .string("outbox")),
                    op.updating("connection", .string("other")), op.updating("effects", .array([.string("read")]))] {
            #expect(!ComponentMessages.isBotWidgetStatus(bad, profile: profile))
        }
        let tile = JSON.object(["presentationVersion": .number(4)])
        let labels = ComponentMessages(["en": .object(["ui.status.ready": .string("Ready {name}")])])
        #expect(throws: (any Error).self) {
            try labels.validate(pages: [tile], manifest: manifest, definitions: ["tile": tile, "definition": definition])
        }
        try labels.validate(pages: [tile], manifest: manifest.updating("id", .string("other")),
                            definitions: ["tile": tile, "definition": definition])
    }
}

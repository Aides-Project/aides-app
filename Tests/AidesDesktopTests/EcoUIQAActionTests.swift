#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension EcoUIQATests {
    /// Check a real read button's action ID, resolved input and single dispatch.
    /// Each Skill's Add button must report the correct unbound setup target.
    /// Deliberately stop at the editor callback, without creating a binding.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_BUTTONS"] != nil))
    func nativeButtons() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_BUTTONS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
            root.appending(path: "research/views/crossref.json").path, "--component-language", "en"])
        let state = ComponentJSON.object(["doi": .string("10.1234/example")])
        var actions: [String] = []
        let form = ComponentRenderer(page: fixture.page, data: [:], state: .constant(state), perform: { action, row in
            actions.append(action)
            #expect(row == .null)
        }, navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
        try await press(form, "component-action-verifydoi")
        try #require(actions == ["verifydoi"])
        let action = try #require(fixture.page.action("verifydoi"))
        let input = try ComponentPage.parameters(action, state: state, row: .null, data: [:], result: nil)
        #expect(input == state)

        try await skillButtons(root: root)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_BUTTONS"] != nil))
    func groupButtons() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_BUTTONS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for language in ["en", "zh-Hans"] {
            let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
                root.appending(path: "encyclopedia/views/wikipedia.json").path, "--component-language", language])
            let state = try #require(fixture.page.content["state"])
                .updating("language", .string("fr")).updating("query", .string("Paris"))
            var actions = [String]()
            let form = ComponentRenderer(page: fixture.page, data: [:], state: .constant(state), perform: { id, row in
                #expect(row == .null)
                actions.append(id)
            }, navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
            try await press(form, "component-action-search")
            try #require(actions == ["search"])
            let action = try #require(fixture.page.action("search"))
            let input = try ComponentPage.parameters(action, state: state, row: .null, data: [:], result: nil)
            #expect(input == .object(["language": .string("fr"), "query": .string("Paris")]))
            print("UIQA encyclopedia search", language)
        }
        try await skillButtons(root: root)
    }

    private func skillButtons(root: URL) async throws {
        func read(_ name: String) throws -> ComponentJSON {
            try ComponentJSONDocument.decode(Data(contentsOf: root.appending(path: name)), path: name)
        }
        let workspace = Workspace(preview: true)
        let area = UUID()
        let packages = try read("index.json").items("packages")
        var count = 0
        for package in packages {
            let id = package.fieldID
            let manifest = try read(id + "/component.json")
            let item = ComponentJSON.object([
                "id": .string(id), "memberAreas": .array([.string(area.uuidString)]),
                "manifest": manifest, "locales": .object([
                    "en": try read(id + "/locales/en.json"), "zh-Hans": try read(id + "/locales/zh-Hans.json")
                ])
            ])
            // Discovery alone cannot authorize setup. Project only declared
            // connector dependencies, scoped to this installation and Area.
            let required = Set(manifest.items("skills").flatMap { $0.strings("requires") }
                .filter { $0.hasPrefix("connector:") }.map { String($0.dropFirst("connector:".count)) })
            let declared = Set(manifest.items("connectors").map(\.fieldID))
            try #require(required.isSubset(of: declared))
            let client = try await skillClient(area: area, item: item, sources: required)
            for skill in manifest.items("skills") {
                var calls = 0
                let entry = ComponentEntrySettings(workspace: workspace, client: client, revision: 1, item: item,
                    entry: skill, kind: "skill", confirmation: .constant(nil), error: .constant(nil),
                    edit: { existing in
                        #expect(existing == nil)
                        calls += 1
                    })
                try await press(entry, "add-binding-" + id + "-skill-" + skill.fieldID)
                #expect(calls == 1)
                count += 1
            }
        }
        try #require(count > 0)
        print("UIQA AX read and skill setup buttons", count)
    }

    /// The native catalog panels replace their package fallback in a live area.
    private func skillClient(area: UUID, item: ComponentJSON, sources: Set<String>,
                             enabled: Bool = true) async throws -> ComponentClient {
        let bindings = sources.sorted().map { source in
            ComponentJSON.object([
                "id": .string(UUID().uuidString), "installation": .string(item.fieldID),
                "kind": .string("connector"), "area": .string(area.uuidString),
                "entry": .string(source), "enabled": .bool(true)
            ])
        }
        let workspace = UUID()
        var reads = 0
        let client = ComponentClient(area: area) { payload in
            guard payload["action"] == .string("catalog"), payload["area"] == .string(area.uuidString),
                  reads == 0 else {
                Issue.record("Unexpected skill transport")
                throw ServerError.invalidResponse
            }
            reads += 1
            return .object([
                "revision": .number(1), "workspaceID": .string(workspace.uuidString),
                "memberships": .bool(true), "componentsAlwaysOn": .number(1), "areaEnabled": .bool(enabled),
                "installations": .array([item]), "bindings": .array(bindings)
            ])
        }
        await client.refresh(force: true)
        try #require(reads == 1 && client.installations == [item] && client.isMember(item))
        try #require(client.areaEnabled == enabled)
        return client
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_BUTTONS"] != nil))
    func skillButtonNeedsAUsableCatalogAndMatchingSource() async throws {
        let area = UUID()
        let workspace = Workspace(preview: true)
        let skill = ComponentJSON.object(["id": .string("outline"), "requires": .array([.string("connector:books")])])
        let item = ComponentJSON.object([
            "id": .string("library"), "memberAreas": .array([.string(area.uuidString)]),
            "manifest": .object(["id": .string("library"), "skills": .array([skill]),
                                 "connectors": .array([.object(["id": .string("books")])])])
        ])
        let missing = ComponentClient(area: area) { _ in
            Issue.record("Setup must not issue a request")
            throw ServerError.invalidResponse
        }
        let disabled = try await skillClient(area: area, item: item, sources: ["books"], enabled: false)
        let unbound = try await skillClient(area: area, item: item, sources: [])
        let ready = try await skillClient(area: area, item: item, sources: ["books"])
        var edits = 0
        for client in [missing, disabled, unbound, ready] {
            let entry = ComponentEntrySettings(workspace: workspace, client: client, revision: 1, item: item,
                entry: skill, kind: "skill", confirmation: .constant(nil), error: .constant(nil),
                edit: { existing in
                    #expect(existing == nil)
                    edits += 1
                })
            try await press(entry, "add-binding-library-skill-outline",
                            absentIn: client === ready ? nil : "component-entry-library-skill-outline")
            #expect(edits == (client === ready ? 1 : 0))
        }
    }

    /// Mount the actual packaged page with a simulated grant, then inspect the
    /// foreground intent at the panel boundary. Never execute it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_PANELS"] != nil))
    func groupPanels() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_PANELS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let shop = GroupShopNativeTests.Host()
        let crm = GroupHubSpotNativeTests.Host()
        await shop.client.refresh(force: true)
        await crm.client.refresh(force: true)
        for language in ["en", "zh-Hans"] {
            let chinese = language == "zh-Hans"
            func page(_ id: String) throws -> ComponentPage {
                let path = root.appending(path: id + "/views/" + id + ".json").path
                return try ComponentPreview.Fixture(arguments: [
                    "--component-preview", path, "--component-language", language
                ]).page
            }
            let store = try page("shopify")
            let deals = try page("hubspot")
            let inventory = try #require(ShopNativeAccess(shop.client, binding: shop.binding, page: store))
            let portal = try #require(HubSpotNativeAccess(crm.client, binding: crm.binding, page: deals))
            var products = [ShopNativeRead]()
            var pipelines = [HubSpotNativeRead]()
            let catalog = ShopNativePanel(access: inventory, selection: nil,
                fields: store.content["state"] ?? .object([:]), language: store.copy.controlLanguage) { products.append($0) }
            let contacts = HubSpotNativePanel(access: portal, selection: nil, language: deals.copy.controlLanguage) { pipelines.append($0) }
            try await press(catalog, "shop-products-1", title: chinese ? "商品" : "Products")
            try await press(contacts, "hubspot-pipelines-1", title: chinese ? "读取销售管道" : "Load pipelines")
            let product = try #require(ShopNativeRead.first("products", shop: shop.shop))
            let pipeline = try #require(HubSpotNativeRead.root("pipelines", portal: crm.portal))
            #expect(products == [product] && pipelines == [pipeline])
            #expect(shop.calls.isEmpty && crm.calls.isEmpty)
            print("UIQA Shopify and HubSpot panel AX buttons", language)
        }
    }

    private func press(_ body: some View, _ identifier: String, title: String? = nil,
                       absentIn row: String? = nil) async throws {
        let type = title == nil ? DesktopTypography() : DesktopTypography(ui: 20)
        let host = NSHostingView(rootView: body.padding().frame(width: title == nil ? 580 : 340)
            .font(type.uiFont(.body)).environment(\.desktopTypography, type))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        var identifiers = Set<String>()
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(70))
            host.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 24, y: 24)))
            var nodes = [host as AnyObject]
            var seen = Set<ObjectIdentifier>()
            while let node = nodes.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if let id = node.accessibilityIdentifier?() { identifiers.insert(id) }
                if row == nil, node.accessibilityIdentifier?() == identifier && node.isAccessibilityEnabled?() != false {
                    if let title {
                        let names = [node.accessibilityLabel?(), node.accessibilityTitle?()].compactMap { $0 }
                        #expect(names.contains(title), "Missing button label: \(title), saw \(names)")
                    }
                    guard node.accessibilityPerformPress?() == true else { continue }
                    try await Task.sleep(for: .milliseconds(40))
                    return
                }
                nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        }
        if let row {
            try #require(identifiers.contains(row))
            #expect(!identifiers.contains(identifier))
            return
        }
        Issue.record("AX action not available: \(identifier), saw \(identifiers.sorted())")
    }
}
#endif

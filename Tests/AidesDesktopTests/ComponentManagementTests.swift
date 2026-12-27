import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor final class ManagementHost {
    let workspace = UUID(), device = UUID()
    let area = Area(name: "Field notes", icon: .book, sortOrder: 0)
    var revision = 10
    var legacyRestriction = false
    var activation = false
    var outdated = false
    var lostWrite = false
    var cached = false
    var writes = [ComponentClient.Payload]()
    var joined = Set<String>()
    var packages: [ComponentJSON] = []

    init() {
        let items = [
            ("library", "Library", "Read and search the documents you choose.", "资料库", "阅读与查找所选文档。"),
            ("calendar", "Calendar", "Review the next seven days of your schedule.", "日历", "查看未来七天的日程安排。"),
            ("finance", "Finance", "Preview CSV imports and check for duplicate records.", "财务", "预览 CSV 导入并检查重复记录。"),
            ("terminal", "Terminal", "Run approved checks and review the results.", "终端", "运行经过批准的检查并复核结果。"),
            ("github", "GitHub", "Review changes and open pull requests.", "GitHub", "查看代码变更和待审合并请求。"),
            ("reading", "Reading lists and reference collections", "Compare quotations from selected books and articles in this collection.", "书籍和文章的阅读计划与原文摘录", "从这份书目所含的文章与书籍中对照已选段落。")
        ]
        for (index, row) in items.enumerated() {
            let package: ComponentJSON = .object([
                "id":.string(UUID().uuidString), "generation":.string(UUID().uuidString), "digest":.string(String(repeating:"a", count:64)),
                "ownerID":.number(368857922), "repositoryID":.number(Double(index + 1)),
                "source":.string("github"), "official":.bool(index < 5),
                "repository":.string("Aides-Project/comp-" + row.0),
                "manifest":.object(["id":.string(row.0), "name":.string(row.1), "description":.string(row.2), "version":.string("1.0.0")]),
                "locales":.object(["en":.object(["component.name":.string(row.1),"component.description":.string(row.2)]),
                                   "zh-Hans":.object(["component.name":.string(row.3),"component.description":.string(row.4)])]),
                "areas":.array([.string(area.id.uuidString)])
            ])
            packages.append(package)
        }
    }

    func makeClient(scoped: Bool = true) -> ComponentClient {
        ComponentClient(area: scoped ? area.id : nil) { [self] payload in
            let action = payload["action"]?.stringValue
            var result: ComponentClient.Payload = ["revision":.number(Double(revision)), "workspaceID":.string(workspace.uuidString)]
            if action == "updates" { return .object(result) }
            if action == "revision" { return .object(result) }
            if action == "catalog" {
                if !outdated {
                    result["memberships"] = .bool(true)
                    result["areaEnabled"] = .bool(!legacyRestriction)
                    if !legacyRestriction { result["componentsAlwaysOn"] = .number(1) }
                    if activation {
                        result["activationVersion"] = .number(1)
                        result["featureSwitchVersion"] = .number(1)
                        result["bindings"] = .array([])
                    }
                }
                result["installations"] = .array(packages.map { item in
                    item.updating("memberAreas", .array(joined.contains(item.fieldID) ? [.string(area.id.uuidString)] : []))
                })
                return .object(result)
            }
            if action == "index" {
                result["deviceID"] = .string(device.uuidString)
                result["schemaVersion"] = .number(1)
                result["registryVersion"] = .number(2)
                result["catalogRevision"] = .number(3)
                result["cached"] = .bool(cached)
                result["issuedAt"] = .string("2026-12-22")
                var selections = ComponentClient.Payload()
                result["entries"] = .array(packages.filter(\.isOfficial).map { item in
                    let id = item["manifest"]!.fieldID
                    selections[id] = .object(["status":.string("installed"), "installation":item["id"]!, "generation":item["generation"]!])
                    return item["manifest"]!.updating("repository",item["repository"])
                        .updating("ownerID",item["ownerID"]).updating("repositoryID",item["repositoryID"])
                        .updating("minAidesVersion",.string("0.5.0")).updating("digest",item["digest"])
                })
                result["selections"] = .object(selections)
                return .object(result)
            }
            guard payload["workspaceID"] == result["workspaceID"], payload["area"] == .string(area.id.uuidString),
                  payload["revision"] == result["revision"] else { throw ServerError.invalidResponse }
            guard let package = packages.first(where: { $0["id"] == payload["installation"] }),
                  payload["generation"] == package["generation"] else { throw ServerError.invalidResponse }
            if activation && (action == "activationPreview" || action == "activate") {
                // Only the two grant-free fixtures below may complete without a review.
                guard ComponentSettingsEntry.list(in: package).isEmpty, !joined.contains(package.fieldID),
                      payload["version"] == package["manifest"]?["version"] else { throw ServerError.invalidResponse }
                let common = ComponentJSON.object(payload.filter {
                    ["workspaceID", "area", "generation", "installation", "activationVersion", "revision", "requestID"].contains($0.key)
                })
                if action == "activationPreview" {
                    return common.updating("entries", .array([])).updating("featureSwitchVersion", .number(1))
                        .updating("digest", package["digest"])
                }
                guard payload["digest"] == package["digest"], payload["requestID"] != nil else { throw ServerError.invalidResponse }
                writes.append(payload)
                revision += 1
                joined.insert(package.fieldID)
                return common.updating("revision", .number(Double(revision))).updating("bindings", .array([]))
                    .updating("datasets", .array([])).updating("pending", .array([]))
            }
            if action == "join" && !activation { joined.insert(package.fieldID) }
            else if action == "leave" { joined.remove(package.fieldID) }
            else { throw ServerError.invalidResponse }
            writes.append(payload)
            revision += 1
            if lostWrite { throw ServerError.invalidResponse }
            return .object([:])
        }
    }
}

@MainActor @Suite(.serialized) struct ComponentManagementTests {
    @Test func membershipDoesNotGrantAccessOrFollowDatasetUsage() async throws {
        let host = ManagementHost()
        let client = host.makeClient()
        await client.refresh()
        #expect(client.members.isEmpty)
        let item = try #require(client.installations.first)
        try await client.setMembership(item, joined:true, at:10)
        #expect(client.members.count == 1 && client.bindings.isEmpty)
        try await client.setMembership(client.members[0], joined:true, at:11)
        #expect(host.writes.count == 1 && host.writes[0]["enabled"] == nil)
        #expect(client.componentsAlwaysOn && client.areaEnabled)
        await #expect(throws: (any Error).self) {
            try await client.setMembership(client.members[0], joined: false, at: 10)
        }
        #expect(client.members.count == 1 && host.writes.count == 1)
        try await client.setMembership(client.members[0], joined: false, at: 11)
        #expect(client.members.isEmpty && client.installations.count == 6)
        host.lostWrite = true
        await #expect(throws: (any Error).self) {
            try await client.setMembership(client.installations[0], joined: true, at: 12)
        }
        #expect(client.members.map(\.fieldID) == [item.fieldID])
        #expect(client.bindings.isEmpty)
        #expect(host.writes.compactMap { $0["action"]?.stringValue } == ["join", "leave", "join"])
    }

    @Test func memberChangesOnAnotherClientNeedAReadbackAndDoNotGrantAccess() async throws {
        let host = ManagementHost()
        let first = host.makeClient(), second = host.makeClient()
        await first.refresh()
        await second.refresh()
        let item = try #require(first.installations.first)
        try await first.setMembership(item, joined: true, at: 10)
        #expect(second.members.isEmpty)
        await second.refresh(force: true)
        let member = try #require(second.members.first)
        #expect(member.fieldID == item.fieldID && member["generation"] == item["generation"])
        try await second.setMembership(member, joined: false, at: 11)
        await first.refresh(force: true)
        #expect(first.members.isEmpty && second.members.isEmpty)
        #expect(first.bindings.isEmpty && second.bindings.isEmpty)
        #expect(first.installations == second.installations)
        #expect(host.writes.count == 2)
    }

    @Test func oldHostAndChangedGenerationCannotEnroll() async throws {
        let host = ManagementHost()
        let client = host.makeClient()
        host.outdated = true
        await client.refresh()
        let item = try #require(client.installations.first)
        #expect(!client.supportsMembership && !client.isMember(item))
        await #expect(throws:(any Error).self) { try await client.setMembership(item, joined:true, at:10) }
        host.outdated = false
        host.packages[0] = host.packages[0].updating("generation", .string(UUID().uuidString))
        await client.refresh(force:true)
        await #expect(throws:(any Error).self) { try await client.setMembership(item, joined:true, at:10) }
        #expect(host.writes.isEmpty)
        #expect(item.componentSymbol == "shippingbox")
    }

    @Test func blockedPackageCannotJoinButCanBeRemoved() async throws {
        let host = ManagementHost()
        host.packages[0] = host.packages[0].updating("incompatible", .bool(true))
        host.packages[1] = host.packages[1].updating("invalid", .bool(true))
        let client = host.makeClient()
        await client.refresh()
        for item in client.installations.prefix(2) {
            #expect(!item.canJoinArea)
            await #expect(throws:(any Error).self) { try await client.setMembership(item, joined:true, at:10) }
        }
        #expect(host.writes.isEmpty)
        host.joined.insert(host.packages[1].fieldID)
        await client.refresh(force:true)
        let member = try #require(client.members.first)
        try await client.setMembership(member, joined:false, at:10)
        #expect(client.members.isEmpty && host.writes.count == 1)
    }

    @Test func symbolsUseOnlyTheDeclaredSystemImage() {
        let manifest = ManagementHost().packages[0]["manifest"]!
        for (value, expected) in [(nil, "shippingbox"), ("   ", "shippingbox"),
                                  ("missing.symbol.example", "shippingbox"), ("book.closed", "book.closed")] {
            let row = manifest.updating("icon", value.map(ComponentJSON.string))
            #expect(row.componentSymbol == expected)
            #expect(ComponentJSON.object(["manifest":row]).componentSymbol == expected)
            #expect(ComponentJSON.object(["manifest":row, "official":.bool(true)]).componentSymbol == expected)
        }
        #expect(NSImage(systemSymbolName: ComponentSymbol.fallback, accessibilityDescription:nil) != nil)
    }

    @Test func editingLegacyBindingKeepsConfiguredState() {
        let raw: ComponentJSON = .object(["enabled":.bool(false),"configuredEnabled":.bool(true)])
        let draft = BindingDraft(existing:raw)
        #expect(draft.value.flag("enabled") && draft.value["configuredEnabled"] == nil)
        #expect(!BindingDraft(existing:raw.updating("configuredEnabled",.bool(false))).value.flag("enabled"))
    }

    @Test func componentCenterNavigationSymbolIsAvailable() {
        #expect(NSImage(systemSymbolName:"square.stack.3d.up", accessibilityDescription:nil) != nil)
    }
}
#if DEBUG
extension ComponentManagementTests {
    // Sheet updates may run outside the test's TaskLocal. Keep their fallback
    // language scoped to this process and restore it after each window.
    func useWindowLanguage(_ language: AppLanguage) -> () -> Void {
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: key)
        var arguments = original
        arguments["aides.language"] = language.rawValue
        defaults.setVolatileDomain(arguments, forName: key)
        return { defaults.setVolatileDomain(original, forName: key) }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"] != nil))
    func nativeManagementWindows() async throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_COMPONENT_EVIDENCE"]))
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "aides.manager." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        let host = ManagementHost()
        let workspace = Workspace(preview:true)
        workspace.deviceID = host.device
        workspace.state.areas = [host.area]
        workspace.previewConnection(.init(mode:.remote("https://studio.example.test")))
        let client = host.makeClient()
        let area = host.area
        host.joined = Set(host.packages.prefix(2).map(\.fieldID))
        await client.refresh()
        try await DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                let restore = useWindowLanguage(language)
                defer { restore() }
                local.language = language
                let dark = language == .simplifiedChinese
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let scheme: ColorScheme = dark ? .dark : .light
                @MainActor func shot(_ name:String, _ body: some View, _ width:CGFloat, _ height:CGFloat, font:Int = 13) async throws {
                    let size = NSRect(x:0,y:0,width:width,height:height)
                    let type = DesktopTypography(ui:font)
                    let root = body.frame(width:width, height:height)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography,type)
                        .environment(\.desktopAccent,DesktopAccent(dark ? .orange : .blue))
                        .environment(\.colorScheme,scheme)
                        .font(type.uiFont(.body))
                    let window = NSWindow(contentRect:size,styleMask:[.titled,.closable,.miniaturizable,.resizable],
                                          backing:.buffered,defer:false)
                    window.appearance = appearance
                    window.isReleasedWhenClosed = false
                    let view = NSHostingView(rootView:root)
                    window.contentView = view
                    defer { window.close() }
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(170))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let data = try #require(image.representation(using:.png,properties:[:]))
                    let file = name + "-" + language.rawValue + (dark ? "-dark" : "-light") + ".png"
                    try data.write(to:folder.appending(path:file))
                }
                host.legacyRestriction = false
                await client.refresh(force: true)
                let members = AreaComponentsSection(workspace: workspace, area: area, client: client, manage: { _ in })
                try await shot("narrow", members, 420, 560, font: 15)
                try await shot("large-font", members, 710, 620, font: 20)
                host.legacyRestriction = true
                await client.refresh(force: true)
                try await shot("legacy-restriction", members, 710, 600)
                let empty = ManagementHost()
                workspace.state.areas = [area, empty.area]
                let none = empty.makeClient()
                await none.refresh()
                try await shot("no-members", AreaComponentsSection(workspace: workspace, area: empty.area,
                    client: none, manage: { _ in }), 710, 550)
                empty.activation = true
                empty.packages = []
                await none.refresh(force: true)
                try await shot("no-packages", AreaAddSheet(workspace: workspace, area: empty.area, client: none), 710, 520)
                host.legacyRestriction = false
                let rails = HStack(spacing:30) {
                    ForEach([11,13,20], id:\.self) { font in
                        VStack(spacing:6) {
                            NavigationRailButton("Update",icon:"arrow.down.circle",highlighted:true,action:{})
                            NavigationRailButton("Components",icon:"square.stack.3d.up",action:{})
                            NavigationRailButton("Settings",icon:"gearshape",action:{})
                        }.environment(\.desktopTypography, DesktopTypography(ui:font))
                    }
                }
                try await shot("rails", rails, 270, 160)
                let blocked = ManagementHost()
                blocked.packages[0] = blocked.packages[0].updating("invalid", .bool(true))
                blocked.packages[1] = blocked.packages[1].updating("incompatible", .bool(true))
                let copy = blocked.packages[4].updating("id", .string(UUID().uuidString))
                    .updating("generation", .string(UUID().uuidString)).updating("source", .string("local"))
                    .updating("official", .bool(false))
                blocked.packages.append(copy)
                blocked.joined = Set(blocked.packages.map(\.fieldID))
                workspace.state.areas = [area, blocked.area]
                let blockedClient = blocked.makeClient()
                await blockedClient.refresh()
                try await shot("blocked-and-same-name", AreaComponentsSection(workspace: workspace, area: blocked.area,
                    client: blockedClient, manage: { _ in }), 820, 720)
                workspace.state.areas = [area]
                let installation = host.makeClient(scoped:false)
                host.cached = false
                try await shot("catalog", WorkspaceComponents(workspace:workspace, review:.constant(nil),client:installation), 730, 580)
                host.cached = true
                try await shot("cached", WorkspaceComponents(workspace:workspace, review:.constant(nil),client:installation), 730, 580)
                host.cached = false
                try await shot("review", OfficialInstallSheet(workspace:workspace,target:.init(id:"library"),client:installation) { _ in }, 610, 500)
                let installed = host.makeClient(scoped:false)
                await installed.refresh(force:true)
                try await shot("installed", ComponentSettings(workspace:workspace,client:installed), 760, 590)
                let setup = try #require(ComponentSetupTarget(host.packages[2],device:host.device,reset:0))
                let scoped = host.makeClient()
                try await shot("join-first", ComponentSettings(workspace:workspace,areaID:area.id,
                    setup:setup,client:scoped,open:{ _ in }), 600, 300)
                workspace.isConnected = false
                try await shot("disconnected", WorkspaceComponents(workspace:workspace, review:.constant(nil),client:installation), 500, 420)
                workspace.isConnected = true
            }
        }
        #expect(host.writes.isEmpty)
    }
}
#endif

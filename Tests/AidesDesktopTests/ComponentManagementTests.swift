import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor private final class ManagementHost {
    let workspace = UUID(), device = UUID()
    let area = Area(name: "Field notes", icon: .book, sortOrder: 0)
    var revision = 10
    var enabled = true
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
                    result["areaEnabled"] = .bool(enabled)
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
            writes.append(payload)
            if action == "areaEnabled", let value = payload["enabled"]?.boolValue {
                enabled = value
            } else if let package = packages.first(where: { $0["id"] == payload["installation"] }),
                      payload["generation"] == package["generation"] {
                if action == "join" { joined.insert(package.fieldID) }
                else if action == "leave" { joined.remove(package.fieldID) }
                else { throw ServerError.invalidResponse }
            } else { throw ServerError.invalidResponse }
            revision += 1
            if lostWrite { throw ServerError.invalidResponse }
            return .object([:])
        }
    }
}

@MainActor struct ComponentManagementTests {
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
        try await client.setAreaEnabled(false, at:11)
        #expect(!client.areaEnabled && client.members.count == 1)
        #expect(host.writes[1]["installation"] == nil)
        await #expect(throws:(any Error).self) { try await client.setAreaEnabled(true, at:11) }
        #expect(!client.areaEnabled && host.writes.count == 2)
        try await client.setMembership(client.members[0], joined:false, at:12)
        #expect(client.members.isEmpty && client.installations.count == 6)
        host.lostWrite = true
        await #expect(throws:(any Error).self) { try await client.setAreaEnabled(true, at:13) }
        #expect(client.areaEnabled && host.writes.count == 4)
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

    @Test func editingDuringPauseKeepsConfiguredStateAndCardLayoutAdapts() {
        let raw: ComponentJSON = .object(["enabled":.bool(false),"configuredEnabled":.bool(true)])
        let draft = BindingDraft(existing:raw)
        #expect(draft.value.flag("enabled") && draft.value["configuredEnabled"] == nil)
        #expect(!BindingDraft(existing:raw.updating("configuredEnabled",.bool(false))).value.flag("enabled"))
        #expect(AreaComponentLayout(width:920,font:13).columns == 2)
        #expect(AreaComponentLayout(width:780,font:13).columns == 1)
        #expect(AreaComponentLayout(width:920,font:20).columns == 1)
        #expect(AreaComponentLayout(width:430,font:13).stacked)
        #expect(NSImage(systemSymbolName:"square.stack.3d.up", accessibilityDescription:nil) != nil)
    }
}
#if DEBUG
extension ComponentManagementTests {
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
                local.language = language
                local.componentLanguage = "follow"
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
                host.enabled = true
                await client.refresh(force:true)
                let manager = AreaComponentsManager(client:client, area:area, browse:{})
                try await shot("members", manager, 920, 600)
                try await shot("narrow", manager, 710, 560, font:15)
                try await shot("stacked", manager, 446, 620, font:18)
                host.enabled = false
                await client.refresh(force:true)
                try await shot("paused", manager, 920, 600)
                let blocked = ManagementHost()
                blocked.packages[0] = blocked.packages[0].updating("invalid",.bool(true))
                blocked.packages[1] = blocked.packages[1].updating("incompatible",.bool(true))
                blocked.packages[2] = blocked.packages[2].updating("manifest",
                    blocked.packages[2]["manifest"]?.updating("icon",.string("questionmark.invalid.symbol")))
                let blockedClient = blocked.makeClient()
                await blockedClient.refresh()
                try await shot("blocked", AreaComponentsManager(client:blockedClient,area:blocked.area,browse:{}), 920, 600)
                let empty = ManagementHost()
                let none = empty.makeClient()
                await none.refresh()
                try await shot("no-members", AreaComponentsManager(client:none,area:empty.area,browse:{}), 910, 550)
                empty.packages = []
                await none.refresh(force:true)
                try await shot("no-packages", AreaComponentsManager(client:none,area:empty.area,browse:{}), 710, 520)
                let switches = VStack {
                    AreaComponentSwitch(enabled:.constant(true), failure:nil, reload:{})
                    Divider()
                    AreaComponentSwitch(enabled:.constant(false), failure:nil, reload:{})
                }.padding(18)
                try await shot("switches", switches, 490, 232, font:15)
                let section = AreaComponentsSection(workspace:workspace,area:area,client:client,browse:{})
                try await shot("group", Form { section }.formStyle(.grouped), 540, 266, font:15)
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
                let package = host.packages.last!
                let resting = AreaComponentCard(name:package.componentName, detail:package.componentSummary,
                                                icon:package.componentSymbol,kind:.add,invalid:false,action:{})
                var hovered = resting
                hovered.previewInteraction = .hover
                var focused = resting
                focused.previewInteraction = .focus
                try await shot("card-states", VStack(spacing:10) { resting; hovered; focused }.padding(), 354, 340)
                var stages = [AreaComponentCard]()
                for step in 0...4 {
                    var frame = hovered
                    frame.previewProgress = Double(step) / 4
                    stages.append(frame)
                }
                try await shot("frames", VStack(spacing:10) {
                    ForEach(stages.indices, id: \.self) { i in stages[i] }
                }.padding(), 354, 540)
                hovered.previewReduced = true
                focused.previewReduced = true
                try await shot("reduced", VStack(spacing:10) {
                    resting; hovered; focused
                }.padding(), 354, 340)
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

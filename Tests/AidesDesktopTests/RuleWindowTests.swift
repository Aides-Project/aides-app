#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct RuleWindowTests {
    nonisolated private static var destination: URL? {
        let environment = ProcessInfo.processInfo.environment
        if let url = environment["AIDES_RULE_CAPTURE"] { return URL(fileURLWithPath: url) }
        return environment["AIDES_SETTINGS_EVIDENCE"].map { URL(fileURLWithPath: $0).appending(path: "area-data") }
    }

    @Test(.enabled(if: destination != nil))
    func actualRulesShowDeviceRolesAndTargetInstructions() async throws {
        _ = NSApplication.shared
        let output = try #require(Self.destination)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.rules." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        try await DesktopLocalization.$shared.withValue(localization) {
            for (locale, dark, ui, width, height) in [
                (AppLanguage.english, false, 13, 820, 522), (.simplifiedChinese, true, 20, 550, 522),
                (.english, true, 20, 320, 300), (.simplifiedChinese, false, 13, 1160, 780)
            ] {
                let zh = locale == .simplifiedChinese
                localization.language = locale
                let workspace = Workspace(preview:true)
                let host = PairedDevice(name:"Studio"), client = PairedDevice(name:"Laptop"), receiver = PairedDevice(name:"Office")
                workspace.state.devices = [host,client,receiver]
                workspace.deviceID = client.id
                workspace.files.board.host = host.id
                let context = Area(name: zh ? "工作" : "Work", icon: .book, sortOrder: 0)
                workspace.state.areas = [context]
                let area = context.id, binding = UUID()
                let row = ComponentJSON.object(["id":.string(UUID().uuidString),"name":.string(zh ? "复习提醒" : "Study reminders"),
                    "creator":.string(client.id.uuidString),"approvedBy":.string(host.id.uuidString),
                    "executor":.string(host.id.uuidString),"target":.string(receiver.id.uuidString),
                    "binding":.string(binding.uuidString),"bindingVersion":.number(1),"trigger":.string("record"),
                    "enabled":.bool(true),"status":.string("ready"),"timeZone":.string("Australia/Melbourne"),
                    "operation":.string("list"),"permission":.string("denied"),"budget":.number(14),"spent":.number(1)])
                let source = ComponentJSON.object(["id":.string(binding.uuidString),"area":.string(area.uuidString),
                    "installation":.string("demo"),"entry":.string("study"),"kind":.string("connector"),
                    "enabled":.bool(true),"operations":.array([.string("list")]),
                    "version":.number(1),"name":.string(zh ? "学习计划" : "Study plan")])
                let operation = ComponentJSON.object(["id":.string("list"),"availability":.array([.string("automation")]),
                    "effects":.array([.string("read")]),"name":.string(zh ? "读取提醒" : "Read reminders")])
                let connector = ComponentJSON.object(["operations":.array([operation])])
                let package = ComponentJSON.object(["id":.string("demo"),"connectors":.object(["study":connector])])
                let dataset = ComponentJSON.object(["id":.string(UUID().uuidString),"area":.string(area.uuidString),
                    "name":.string(zh ? "参考资料" : "Source documents"),"documents":.bool(true),"revision":.number(3)])
                let copy = ComponentJSON.object(["id":.string(UUID().uuidString),"binding":.string(dataset.fieldID),
                    "name":.string(zh ? "明年第一季度复习安排与考试范围.txt" : "Next year's study and review schedule.txt"),
                    "version":.number(2)])
                let service = ComponentClient(area:area) { payload in
                    if payload["action"] == .string("revision") { return .object(["revision":.number(1)]) }
                    #expect(payload["action"] == .string("catalog"))
                    return .object(["revision":.number(1),"installations":.array([package]),"bindings":.array([source]),
                                    "areaEnabled":.bool(true),"rules":.array([row]),"datasets":.array([dataset]),"copies":.array([copy])])
                }
                await service.refresh()
                try #require(service.rules.count == 1)
                let size = NSRect(x: 0, y: 0, width: width, height: height)
                let typography = DesktopTypography(ui: ui, code: 13)
                let rules = ComponentRules(workspace: workspace, client: service, revision: 1, confirmation: .constant(nil),
                                           error: .constant(nil))
                let scope = try #require(AreaDataScope(workspace, client: service, revision: 1))
                @MainActor func capture(_ name: String, _ content: some View) async throws {
                    let body = content.defaultAppStorage(preferences)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .buttonStyle(.desktopFlat).desktopColors()
                        .environment(\.desktopTypography, typography)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.locale, L10n.locale)
                        .font(typography.uiFont(.body)).frame(width: size.width, height: size.height)
                    let view = NSHostingView(rootView: body)
                    let window = NSWindow(contentRect: size, styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(200))
                    view.layoutSubtreeIfNeeded()
                    #expect(!window.isVisible && view.bounds.size == size.size)
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    let file = "\(name)-\(locale.rawValue)-\(width).png"
                    try png.write(to: output.appending(path: file))
                    if name == "review", (zh && width == 550) || (!zh && width == 820) {
                        try png.write(to: output.appending(path: zh ? "rules-zh.png" : "rules-en.png"))
                    }
                }
                try await capture("list", rules)
                try await capture("review", rules.review(row))
                try await capture("create", ComponentRuleEditor(workspace: workspace, client: service, pin: scope, close: {}))
                try await capture("data", ComponentDataSettings(workspace: workspace, client: service, revision: 1,
                    confirmation: .constant(nil), error: .constant(nil)))
            }
        }
    }
}
#endif

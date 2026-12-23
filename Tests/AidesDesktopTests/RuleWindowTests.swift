#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct RuleWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_RULE_CAPTURE"] != nil))
    func actualRulesShowDeviceRolesAndTargetInstructions() async throws {
        let output = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_RULE_CAPTURE"]))
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.rules." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        try await DesktopLocalization.$shared.withValue(localization) {
            for dark in [false,true] {
                localization.language = dark ? .simplifiedChinese : .english
                let workspace = Workspace(preview:true)
                let host = PairedDevice(name:"Studio"), client = PairedDevice(name:"Laptop"), receiver = PairedDevice(name:"Office")
                workspace.state.devices = [host,client,receiver]
                workspace.deviceID = client.id
                workspace.files.board.host = host.id
                let area = UUID(), binding = UUID()
                let row = ComponentJSON.object(["id":.string(UUID().uuidString),"name":.string(dark ? "复习提醒" : "Study reminders"),
                    "creator":.string(client.id.uuidString),"approvedBy":.string(host.id.uuidString),
                    "executor":.string(host.id.uuidString),"target":.string(receiver.id.uuidString),
                    "binding":.string(binding.uuidString),"bindingVersion":.number(1),"trigger":.string("record"),
                    "enabled":.bool(true),"status":.string("ready"),"timeZone":.string("Australia/Melbourne"),
                    "operation":.string("list"),"permission":.string("denied"),"budget":.number(14),"spent":.number(1)])
                let source = ComponentJSON.object(["id":.string(binding.uuidString),"area":.string(area.uuidString),
                    "installation":.string("demo"),"entry":.string("study"),
                    "version":.number(1),"name":.string(dark ? "学习计划" : "Study plan")])
                let operation = ComponentJSON.object(["id":.string("list"),"name":.string(dark ? "读取提醒" : "Read reminders")])
                let connector = ComponentJSON.object(["operations":.array([operation])])
                let package = ComponentJSON.object(["id":.string("demo"),"connectors":.object(["study":connector])])
                let service = ComponentClient(area:area) { payload in
                    #expect(payload["action"] == .string("catalog"))
                    return .object(["revision":.number(1),"installations":.array([package]),"bindings":.array([source]),
                                    "areaEnabled":.bool(true),"rules":.array([row])])
                }
                await service.refresh()
                try #require(service.rules.count == 1)
                let size = NSRect(x:0,y:0,width:dark ? 410 : 480,height:dark ? 635 : 530)
                let typography = DesktopTypography(ui:dark ? 18 : 14,code:13)
                let content = Form {
                    ComponentRules(workspace:workspace,client:service,revision:1,confirmation:.constant(nil),error:.constant(nil))
                }.formStyle(.grouped).environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                    .font(typography.uiFont(.body)).frame(width:size.width,height:size.height)
                let view = NSHostingView(rootView:content)
                let window = NSWindow(contentRect:size,styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(350))
                view.layoutSubtreeIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:bitmap)
                let png = try #require(bitmap.representation(using:.png,properties:[:]))
                try png.write(to:output.appending(path:dark ? "rules-zh.png" : "rules-en.png"))
            }
        }
    }
}
#endif

#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run only on the synthetic, credential-free component checkout. Never attach
/// to a running workspace, send global events, or display a key window.
@MainActor
struct GitHubPullWindowTests {
    private func elements(_ host: NSView) -> [AnyObject] {
        var pending: [AnyObject] = [host]
        var seen = Set<ObjectIdentifier>(), result = [AnyObject]()
        while let item = pending.popLast(), seen.count < 500 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            result.append(item)
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return result
    }

    private final class Recorder { var calls: [String] = [] }

    private func panel(_ fixture: ComponentPreview.Fixture, mode: String, recorder: Recorder) async throws -> AnyView {
        let area = UUID()
        let descriptor = try #require(fixture.data["githubPreview"])
        let repo = "example/demo"
        let manifest = ComponentJSON.object(["id":.string("github")])
        let connection = ComponentJSON.object(["id":.string("account"),"origin":.string("https://api.github.com")])
        let package = ComponentJSON.object([
            "id":.string("installed"),"manifest":manifest,"locales":.object(fixture.page.copy.tables),
            "connectors":.object(["repository":.object(["connections":.array([connection])])]),
            "presentations":.object(["view.pulls":.number(4)])])
        let common = ComponentJSON.object(["area":.string(area.uuidString),"installation":.string("installed"),
                                           "version":.number(1),"enabled":.bool(true)])
        let limited = mode == "limited"
        let operations = descriptor.items("operations") + (mode == "write" ? [.string("post")] : [])
            + (limited ? [.string("checks")] : [])
        let inspection = limited ? ComponentJSON.object([
            "checksStatus":.string("ok"),"commentsStatus":.string("limit"),"partial":.bool(true),
            "checksPages":.number(1),"commentsPages":.number(0),"items":.array([
                .object(["kind":.string("Check"),"name":.string("Synthetic build"),"detail":.string("success")]),
                .object(["kind":.string("Comments"),"name":.string(""),"detail":.string("limit")])
            ])]) : descriptor["inspect"] ?? .null
        let connector = common.updating("id",.string("grant")).updating("entry",.string("repository"))
            .updating("kind",.string("connector")).updating("resources",.array([.string(repo)]))
            .updating("operations",.array(operations)).updating("availableOperations",.array(operations))
        let view = common.updating("id",.string("view")).updating("entry",.string("pulls"))
            .updating("kind",.string("view")).updating("connector",.string("grant")).updating("connectorVersion",.number(1))
            .updating("configuration",.object(["resource":.string(repo)]))
        let client = ComponentClient(area:area) { payload in
            switch payload["action"] {
            case .string("catalog"):
                return .object(["installations":.array([package]),"bindings":.array([view,connector]),"revision":.number(1)])
            case .string("page"): return .object(["page":fixture.page.content])
            case .string("invoke"):
                let op = try #require(payload["operation"]?.stringValue)
                recorder.calls.append(op)
                #expect(payload["input"]?["resource"] == .string(repo))
                if op == "inspect" {
                    let row = try #require(fixture.data["pulls"]?.items("items").first { $0["number"] == payload["input"]?["number"] })
                    #expect(row["sha"] == payload["input"]?["sha"])
                    #expect(row["headSource"] == payload["input"]?["headSource"])
                    return .object(["status":.string("ok"),"data":inspection])
                }
                try #require(op == "open-pulls" && payload["readOnly"] == .bool(true))
                return .object(["status":.string("ok"),"data":fixture.data["pulls"] ?? .null])
            default:
                Issue.record("Unexpected operation in read-only test")
                throw ServerError.invalidResponse
            }
        }
        client.componentPreferences = fixture.page.copy.preferences
        await client.refresh()
        let panel = ComponentPanel(workspace:Workspace(preview:true),client:client,binding:view,
                                   alias:"",label:"Synthetic",inbox:nil,navigate:{ _ in false },daySelection:.constant(nil))
        return AnyView(ScrollView { panel.padding(20) })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GITHUB_PULLS_PACKAGE"] != nil))
    func inspectExampleWithIndependentGrantsAndOutcomes() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var ownWindows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&ownWindows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_GITHUB_PULLS_PACKAGE"])
        let folder = ProcessInfo.processInfo.environment["AIDES_GITHUB_PULLS_IMAGES"]
        let suite = "aides.github.test." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let settings = DesktopLocalization(preferences:prefs)
        let defaults = UserDefaults.standard
        let original = defaults.volatileDomain(forName:UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(original,forName:UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(settings) {
            for (tag, mode) in [("en","preview"),("en","read"),("zh-Hans","read"),("zh-Hans","write"),("en","limited")] {
                let writable = mode == "write"
                let dark = tag == "zh-Hans"
                // SwiftUI can schedule body updates outside the task-local scope.
                var overrides = original
                overrides["aides.language"] = tag
                defaults.setVolatileDomain(overrides,forName:UserDefaults.argumentDomain)
                settings.language = dark ? .simplifiedChinese : .english
                let args = ["--component-preview",root + "/component/views/pulls.json","--state","normal",
                            "--component-language",tag,"--fixture",root + "/test/fixtures/preview.json"]
                let fixture = try ComponentPreview.Fixture(arguments:args)
                let access = try #require(fixture.github)
                try #require(access.canInspect && !access.canPost && access.independent)
                let result = try #require(fixture.data["githubPreview"]?["inspect"])
                let copy = fixture.page.copy
                let notice = try #require(GitHubPullSection(.checks,result:result,copy:copy).notice)
                #expect(notice == copy.tables[tag]?.text("ui.status.patChecks"))
                #expect(GitHubPullSection(.comments,result:result,copy:copy).notice == nil)
                let typography = DesktopTypography(ui:dark ? 18 : 14)
                let recorder = Recorder()
                let content = mode == "preview" ? AnyView(ComponentPreview(arguments:args)) :
                    try await panel(fixture,mode:mode,recorder:recorder)
                let body = content
                    .frame(width:dark ? 480 : 650,height:writable ? 855 : 745)
                    .background(Color(nsColor:.windowBackgroundColor)).font(typography.uiFont(.body))
                    .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
                let host = NSHostingView(rootView:body)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:host.fittingSize),
                                      styleMask:.titled,backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.contentView = host
                try #require(AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&ownWindows) == .success)
                _ = host.accessibilityHitTest(window.convertPoint(toScreen:.init(x:20,y:20)))
                @MainActor func settle() async throws {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(200))
                    host.layoutSubtreeIfNeeded()
                }
                @MainActor func find(_ id: String) -> AnyObject? {
                    elements(host).first { $0.accessibilityIdentifier?() == id }
                }
                try await settle()
                let record = try #require(find("component-record"))
                try #require(record.accessibilityPerformPress?() == true)
                try await settle()
                #expect((find("component-action-post") != nil) == writable)
                #expect(elements(host).contains { $0.accessibilityRole?() == .textField } == writable)
                let button = try #require(find("component-action-inspect"))
                try #require(button.accessibilityPerformPress?() == true)
                try await settle()
                #expect(find("github-checks") != nil && find("github-comments") != nil)
                #expect(find("component-action-inspect")?.isAccessibilityEnabled?() == true)
                let expectedNotice = mode == "limited" ? copy.message("ui.status.limit") : notice
                let text = try #require(expectedNotice)
                let notices = elements(host).compactMap { item -> String? in
                    guard item.accessibilityRole?() == .staticText else { return nil }
                    return item.accessibilityValue?()
                }
                #expect(notices.contains(text))
                #expect((find("component-action-post") != nil) == writable)
                #expect(!window.isVisible)
                if mode != "preview" { #expect(recorder.calls == ["open-pulls","inspect"]) }
                if let folder {
                    let image = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                    host.cacheDisplay(in:host.bounds,to:image)
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    try bytes.write(to:URL(fileURLWithPath:folder).appending(path:"pulls-" + mode + "-" + tag + ".png"))
                }
            }
        }
    }
}
#endif

#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Supply a verified, unpacked component. This exercises its actual host
/// declarations and view schemas without requesting an account or network.
@MainActor
struct ComponentMailWidgetPackageTests {
    @MainActor private final class Catalog {
        var value: ComponentJSON = .null
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_MAIL_WIDGET_PACKAGE"] != nil))
    func installedPagesUseOneCounterAndRevalidateTheOriginalAccount() async throws {
        let packagePath = try #require(ProcessInfo.processInfo.environment["AIDES_MAIL_WIDGET_PACKAGE"])
        func read(_ name:String) throws -> ComponentJSON {
            let url = URL(fileURLWithPath:packagePath).appending(path:name)
            return try JSONDecoder().decode(ComponentJSON.self,from:Data(contentsOf:url))
        }
        let unpacked = try UnpackedComponentFixture(at: URL(filePath: packagePath))
        let manifest = unpacked.manifest
        let tables = try ["en":read("locales/en.json"),"zh-Hans":read("locales/zh-Hans.json")]
        let suite = "aides.mail.widget." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            let area = UUID()
            for entry in manifest.items("widgets") {
                let raw = try read(entry.text("entry"))
                let widget = try unpacked.liveWidget(entry.fieldID)
                #expect(widget["widgetPresentation"] == nil)
                let presentation = try WidgetPresentation.parse(raw)
                try presentation?.validate(locales: tables)
                var template = ComponentJSON.object(["size": .string(WidgetGridSize.resolved(raw["size"]?.stringValue).rawValue)])
                if let declaration = raw["widgetPresentation"] {
                    template = template.updating("widgetPresentation", declaration)
                } else {
                    template = template.updating("legacyKind", .string(WidgetSampleKind.derive(page: raw).rawValue))
                }
                #expect(try WidgetPresentation.parse(template) == presentation)
                let provider = widget.text("target")
                let definition = try unpacked.connector(provider)
                let package = ComponentJSON.object(["id":.string("test-install"),"manifest":manifest,
                    "presentations":.object(["view."+provider:.number(4)]),
                    "widgetTemplates":.object([entry.fieldID:template]),
                    "connectors":.object([provider:definition]),"locales":.object(tables)])
                let mail = try #require(MailWidget(entry:entry,package:package))
                #expect(mail.accepts(widget))
                #expect(MailWidgetCounter.offered(by:definition,provider:provider) == MailWidgetCounter.optionalScopes)
                let account = ComponentJSON.object(["id":.string("account1"),"entry":.string(provider),
                    "declaration":.string(provider),"method":.string(MailOAuthProvider(rawValue:provider) == nil ? "appPassword" : "oauth"),
                    "origin":try #require(definition.items("connections").first?["origin"]),"name":.string("Studio"),
                    "installation":.string("test-install"),"scopes":.array((["mail.list","mail.sync"] +
                        [mail.counter.scope].compactMap { $0 }).map(ComponentJSON.string))])
                let link = ComponentJSON.object(["area":.string(area.uuidString),"installation":.string("test-install"),
                    "entry":.string(provider),"kind":.string("connector"),"id":.string("link"),"enabled":.bool(true),
                    "version":.number(1),"connection":account["id"]!,
                    "operations":.array([.string("refresh"),.string(mail.counter.rawValue),.string("folders"),.string("inbox")])])
                let view = link.updating("id",.string("reader")).updating("kind",.string("view"))
                    .updating("connector",link["id"]).updating("connectorVersion",link["version"])
                    .updating("operations",nil).updating("connection",nil)
                let source = view.updating("kind",.string("widget")).updating("id",.string("counter")).updating("entry",entry["id"])
                let rule = ComponentJSON.object(["binding":.string("link"),"trigger":.string("schedule"),
                    "network":.bool(true),"enabled":.bool(true),"operation":.string("refresh")])
                let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([package]),
                    "connections":.array([account,account.updating("id",.string("account2"))]),"rules":.array([rule]),
                    "bindings":.array([link,source,view])])
                let active = Catalog()
                active.value = catalog
                let client = ComponentClient(area:area) { input in
                    #expect(input["action"] == .string("catalog"))
                    return active.value
                }
                await client.refresh(force:true)
                #expect(client.pages("widget") == [source])
                #expect(await client.confirmMailDestination(provider,from:source))
                #expect(client.pageDestination(provider,from:source) == "reader")
                #expect(client.pageDestination("other",from:source) == nil)
                active.value = catalog.updating("bindings",.array([link.updating("operations",.array([
                    .string("refresh"),.string(mail.counter.rawValue)])),source,view]))
                #expect(await !client.confirmMailDestination(provider,from:source))
                active.value = catalog
                await client.refresh(force:true)
                active.value = catalog.updating("bindings",.array([link.updating("connection",.string("account2")),source,view]))
                #expect(await !client.confirmMailDestination(provider,from:source))
                active.value = catalog
                await client.refresh(force:true)
                let switched = link.updating("connection",.string("account2")).updating("version",.number(2))
                active.value = catalog.updating("bindings",.array([switched,source,view])).updating("revision",.number(2))
                #expect(await !client.confirmMailDestination(provider,from:source))
                #expect(client.pages("widget").isEmpty)
                for tag in ["en","zh-Hans"] {
                    local.language = tag == "en" ? .english : .simplifiedChinese
                    let page = try ComponentPage(widget,tables:tables,preferences:[tag])
                    #expect(page.title == tables[tag]?.text("widget." + entry.fieldID + ".name"))
                    if provider == "imap" {
                        let sample = ComponentJSON.object(["status":.string(mail.counter == .pending ? "partial" : "ok"),
                            (mail.counter == .snapshot ? "unread" : "count"):.number(3),
                            "updated":.string("2026-12-02T08:00:00Z"),"stale":.bool(mail.counter == .today)])
                        try await capture(MailWidgetContent(counter:mail.counter,account:account,page:page,response:sample),
                                          name:entry.fieldID,tag:tag,width:272)
                        if mail.counter == .pending {
                            let draft = ComponentAccountDraft(scopeText:"mail.list, mail.sync, mail.pending")
                            let scopes = ["mail.list","mail.sync"] + MailWidgetCounter.optionalScopes
                            let form = Form {
                                MailAccountPermissions(profile:nil,scopes:scopes,draft:.constant(draft))
                            }.formStyle(.grouped).frame(height:470)
                            try await capture(form,name:"permissions",tag:tag,width:452)
                            for status in ["empty","restricted"] {
                                try await capture(MailWidgetContent(counter:mail.counter,account:account,page:page,
                                    response:sample.updating("status",.string(status))),name:status,tag:tag,width:272)
                            }
                        }
                    }
                }
            }
            #expect(manifest.items("widgets").count == 16)
        }
    }

    private func capture(_ view:some View,name:String,tag:String,width:CGFloat) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_MAIL_WIDGET_CAPTURE"] else { return }
        let folder = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let dark = tag != "en"
        let type = DesktopTypography(ui:dark ? 18 : 14)
        let body = view.padding(16).frame(width:width,alignment:.leading)
            .background(Color(nsColor:.windowBackgroundColor))
            .environment(\.desktopTypography,type).environment(\.colorScheme,dark ? .dark : .light)
            .font(type.uiFont(.body))
        let hosting = NSHostingView(rootView:body)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:hosting.fittingSize),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(90))
        hosting.layoutSubtreeIfNeeded()
        let image = try #require(hosting.bitmapImageRepForCachingDisplay(in:hosting.bounds))
        hosting.cacheDisplay(in:hosting.bounds,to:image)
        let bytes = try #require(image.representation(using:.png,properties:[:]))
        try bytes.write(to:folder.appending(path:name+"-"+tag+".png"))
    }
}
#endif

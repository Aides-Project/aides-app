import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Point AIDES_DRIVE_PAGING_PACKAGES at legacy/, onedrive/ and googledrive/
/// extracted component archives. Only synthetic service responses are used.
@MainActor struct ComponentDrivePackageTests {
    typealias JSON = ComponentJSON

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_DRIVE_PAGING_PACKAGES"] != nil))
    func actualPackageFirstPageAndContinuation() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_DRIVE_PAGING_PACKAGES"]))
        for folder in ["legacy","onedrive","googledrive"] {
            let legacy = folder == "legacy"
            let name = legacy ? "onedrive" : folder
            let profile = try #require(ComponentStorageProfile(rawValue:name))
            let resource = profile == .onedrive ? "D/F" : "DF"
            func read(_ path:String) throws -> JSON {
                try JSONDecoder().decode(JSON.self,from:Data(contentsOf:root.appending(path:folder).appending(path:path)))
            }
            let unpacked = try UnpackedComponentFixture(at: root.appending(path: folder))
            let manifest = unpacked.manifest
            let operations = try unpacked.connector(name)
            let tables = ["en":try read("locales/en.json"),"zh-Hans":try read("locales/zh-Hans.json")]
            let area = UUID()
            let row = JSON.object(["area":.string(area.uuidString),"installation":.string("demo"),
                                   "version":.number(1),"enabled":.bool(true)])
            let account = JSON.object(["id":.string("account"),"name":.string("Studio"),"installation":.string("demo"),
                "origin":.string(profile.origin),"entry":.string(name),"method":.string(profile.method),
                "declaration":.string(name),"scopes":.array(profile.permissions.map(JSON.string))])
            let connector = row.updating("name",.string("Reports")).updating("id",.string("connector")).updating("kind",.string("connector"))
                .updating("entry",.string(name)).updating("connection",.string("account"))
                .updating("resources",.array([.string(resource)])).updating("operations",.array([.string("browse"),.string("list")]))
            let package = JSON.object(["id":.string("demo"),"manifest":manifest,"locales":.object(tables),"connectors":.object([name:operations])])
            let entries = manifest.items("views")
            try #require(!entries.isEmpty)
            for entry in entries {
                let view = row.updating("id",.string("view")).updating("kind",.string("view"))
                    .updating("entry",.string(entry.fieldID)).updating("connector",.string("connector"))
                    .updating("connectorVersion",.number(1))
                let catalog = JSON.object(["revision":.number(1),"installations":.array([package]),
                    "connections":.array([account]),"bindings":.array([view,connector])])
                let definition = try read(entry.text("entry"))
                let sample = JSON.object(["id":.string("A"),"title":.string("Reports"),"type":.string("folder"),
                    "version":.string("row1"),"path":.string("A"),"modified":.string("2026-10-01T10:00:00Z")])
                var inputs = [JSON]()
                let client = ComponentClient(area:area) { request in
                    switch request["action"] {
                    case .string("catalog"): return catalog
                    case .string("page"): return .object(["page":definition])
                    case .string("invoke"):
                        guard request["operation"] == .string("browse"), request["readOnly"] == .bool(true),
                              let input = request["input"] else { throw ServerError.invalidResponse }
                        inputs.append(input)
                        return .object(["status":.string("ok"),"data":.object(["items":.array([sample]),"status":.string("ok"),
                            "resource":.string(resource),"version":.string("v1"),"folder":.string(""),"next":.number(37)])])
                    default: throw ServerError.invalidResponse
                    }
                }
                await client.refresh()
                let response = try await client.pageRequest("page",binding:view)
                let page = try ComponentPage(response["page"] ?? .null,tables:tables,preferences:["zh-Hans"])
                let listing = try #require(client.driveListing(page,binding:view))
                #expect(listing.paged == !legacy && listing.local == nil)
                let state = try #require(page.content["state"])
                let batch = try await PageReadBatch.load(page,fields:state,only:client.storageSources(page,binding:view),
                    drive:listing,invoke:{ source in
                        try await client.pageRequest("invoke",binding:view,fields:[
                            "operation":.string(source.text("operation")),"source":.string(source.fieldID),
                            "input":try ComponentPage.parameters(source,state:state,row:.null),"readOnly":.bool(true)])
                    },accept:{ _ in true },purge:{ _ in Issue.record("Unexpected denial") })
                #expect(inputs.count == 1 && inputs.first?["folder"] == .string("") && batch.failures.isEmpty)
                var paging = ComponentDrivePaging()
                let offered = paging.page(listing.remote,listing:listing,fields:state,data:batch.data)
                if legacy {
                    #expect(inputs.first?["offset"] == nil && inputs.first?["query"] == nil && offered == nil)
                } else {
                    #expect(inputs.first?["offset"] == .number(0) && inputs.first?["query"] == .string(""))
                    let current = try #require(offered)
                    let next = paging.move(.next,on:current,listing:listing,fields:state,data:batch.data)
                    let nextInput = try ComponentPage.parameters(listing.browse,state:try #require(next),row:.null)
                    #expect(nextInput["offset"] == .number(37))
                }
                #if DEBUG
                if !legacy, entry.fieldID == "files", let path = ProcessInfo.processInfo.environment["AIDES_DRIVE_PAGING_WINDOWS"] {
                    try await capturePanel(path,client:client,view:view,dark:profile != .onedrive,inputs:{ inputs })
                }
                #endif
                client.invalidate()
                #expect(client.driveListing(page,binding:view) == nil)
            }
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension ComponentDrivePackageTests {
    private func capturePanel(_ path: String, client: ComponentClient, view: JSON,
                              dark: Bool, inputs: () -> [JSON]) async throws {
        let dir = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let suite = "aides.drive.window." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let settings = DesktopLocalization(preferences:prefs)
        settings.language = dark ? .simplifiedChinese : .english
        client.componentPreferences = [settings.language.rawValue]
        try await DesktopLocalization.$shared.withValue(settings) {
            let panel = ComponentPanel(workspace:Workspace(preview:true),client:client,binding:view,
                alias:dark ? "已授权文件" : "OneDrive files",label:"Sample",inbox:nil,
                navigate:{ _ in false },daySelection:.constant(nil))
            let typography = DesktopTypography(ui:dark ? 17 : 14)
            let width:CGFloat = dark ? 380 : 650
            let body = panel.padding(18).frame(width:width,alignment:.leading)
                .background(dark ? Color(white:0.1) : Color.white).font(typography.uiFont(.body))
                .environment(\.desktopTypography,typography).environment(\.colorScheme,dark ? .dark : .light)
            let host = NSHostingView(rootView:body)
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:host.fittingSize),styleMask:.titled,
                                  backing:.buffered,defer:false)
            window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            @MainActor func settle() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(180))
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
            }
            @MainActor func search(in node:NSView) -> NSTextField? {
                if let field = node as? NSTextField, field.isEditable { return field }
                for subview in node.subviews {
                    if let field = search(in:subview) { return field }
                }
                return nil
            }
            try await settle()
            #expect(!window.isVisible && host.bounds.width == width)
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
            host.cacheDisplay(in:host.bounds,to:bitmap)
            let png = try #require(bitmap.representation(using:.png,properties:[:]))
            try png.write(to:dir.appending(path:dark ? "F06.ui-google-zh.png" : "F06.ui-one-en.png"))
            let field = try #require(search(in:host))
            try #require(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            // Deliver keys only to the isolated, hidden search editor.
            for (key,code) in [("x",7),("\r",36)] {
                let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
                    timestamp:0,windowNumber:window.windowNumber,context:nil,characters:key,
                    charactersIgnoringModifiers:key,isARepeat:false,keyCode:UInt16(code)))
                editor.keyDown(with:event)
                try await settle()
            }
            #expect(inputs().last?["query"] == .string("x"))
            try #require(window.makeFirstResponder(field))
            let nextEditor = try #require(field.currentEditor() as? NSTextView)
            nextEditor.selectAll(nil)
            nextEditor.deleteBackward(nil)
            try await settle()
            #expect(inputs().last?["query"] == .string("") && inputs().last?["offset"] == .number(0))
        }
    }
}
#endif

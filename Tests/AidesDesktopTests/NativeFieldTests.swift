import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct NativeFieldTests {
    private func json(_ s:String) throws -> ComponentJSON {
        try JSONDecoder().decode(ComponentJSON.self,from:Data(s.utf8))
    }

    @Test func canonicalNumbersIntervalsAndScopedFields() throws {
        let money = try json(#"{"type":"decimal","scale":2}"#)
        #expect(PageField.canonical("999999999999999999999999,09",node:money,locale:Locale(identifier:"de")) == .string("999999999999999999999999.09"))
        #expect(PageField.canonical("0.001",node:money) == nil)
        let integer = try json(#"{"type":"number","integer":true}"#)
        #expect(PageField.canonical("100",node:integer) == .number(100))
        #expect(PageField.canonical("1.1",node:integer) == nil)
        let range = try json(#"{"type":"dateRange","required":true}"#)
        #expect(!PageField.valid(range,value:nil,choices:[]))
        #expect(!PageField.valid(range,value:try json(#"{"start":"2028-03-01","end":"2028-02-29"}"#),choices:[]))
        #expect(PageField.valid(range,value:try json(#"{"start":"2028-02-29","end":"2028-03-01"}"#),choices:[]))
        let multi = try json(#"{"type":"multiselect","id":"tags","required":true}"#)
        #expect(!PageField.valid(multi,value:.array([.string("revoked")]),choices:["other"]))
        let file = try json(#"{"type":"file","required":true}"#)
        #expect(!PageField.valid(file,value:try json(#"{"id":"foreign","version":1}"#),choices:["bound"]))
        let formatter = PageField.formatter(zone:try #require(TimeZone(identifier:"America/New_York")))
        #expect(formatter.string(from:try #require(formatter.date(from:"2026-03-08"))) == "2026-03-08")
    }

    @Test func editingCopiesOnlyMappedFieldsAndKeepsRevision() throws {
        let input = try json(#"{"type":"multiline","id":"body","initialField":"text"}"#)
        let state = ComponentPage.reset([input],in:.object([:]),defaults:nil,row:try json(#"{"text":"Hello","version":2}"#))
        #expect(state.text("body") == "Hello" && state["version"] == nil)
        let action = try json(#"{"input":{"id":"$new.id","revision":"$data.rows.revision","body":"$state.body"}}"#)
        let mapped = try ComponentPage.parameters(action,state:state,row:.null,data:["rows":.object(["revision":.number(4)])])
        #expect(UUID(uuidString:mapped.fieldID) != nil && mapped["revision"] == .number(4))
    }

    @Test func committedCreationConsumesOnlyItsOwnDraft() throws {
        let insert = try json(#"{"input":{"records":[{"id":"$new.id"}]}}"#)
        let edit = try json(#"{"input":{"records":[{"id":"$row.id"}]}}"#)
        let saved = try json(#"{"changed":1,"revision":3}"#)
        #expect(ComponentPage.completedInsert(insert,result:saved))
        #expect(!ComponentPage.completedInsert(edit,result:saved))
        #expect(!ComponentPage.completedInsert(insert,result:nil))
        #expect(!ComponentPage.completedInsert(insert,result:.object(["changed":.number(0)])))
        let fields = try json(#"{"title":"Draft","status":"done","search":"Retain"}"#)
        let nodes = try json(#"[{"type":"input","id":"title"},{"type":"segmented","id":"status"}]"#)
        let fresh = ComponentPage.reset(nodes.arrayValue ?? [],in:fields,defaults:.object(["status":.string("open")]))
        #expect(fresh["title"] == nil && fresh.text("status") == "open" && fresh.text("search") == "Retain")
    }

    @Test func partialRefreshPurgesOnlyRevokedSourcesAndRejectsLateResults() async throws {
        let page = try ComponentPage(json(#"""
        {"title":"Mixed","layout":[{"type":"text","text":"Data"}],"dataSources":[
         {"id":"first","operation":"read"},{"id":"lost","operation":"read"},
         {"id":"blocked","operation":"read"},{"id":"slow","operation":"read"},
         {"id":"second","operation":"read"}]}
        """#))
        var revoked = [String]()
        let batch = try await PageReadBatch.load(page, fields:.null, invoke: { source in
            switch source.fieldID {
            case "lost": return .object(["status":.string("denied")])
            case "blocked": throw ServerError.response(status:403,message:"Access denied")
            case "slow": throw ServerError.response(status:503,message:"Offline")
            default:
                if source.fieldID == "second" { #expect(revoked == ["lost","blocked"]) }
                return .object(["data":.string(source.fieldID),"recordOffers":.array([.string("offer")])])
            }
        }, accept:{ _ in true }, purge:{ revoked.append($0) })
        #expect(Set(batch.data.keys) == ["first","second"])
        #expect(Set(batch.offers.keys) == ["first","second"])
        #expect(batch.failures.count == 3)
        let late = Task { @MainActor in
            try await PageReadBatch.load(page,fields:.null,invoke:{ _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .object(["data":.string("obsolete")])
            },accept:{ _ in Issue.record("Cancelled response was processed"); return false },purge:{ _ in })
        }
        await #expect(throws: CancellationError.self) { try await late.value }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_NATIVE_PREVIEWS"] != nil))
    func previewMatrix() async throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_NATIVE_PREVIEWS"]))
        let fm = FileManager.default, output = folder.appending(path:"evidence")
        try fm.createDirectory(at:output,withIntermediateDirectories:true)
        let suite = "aides.native."+UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:prefs)
        var count = 0
        try await DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english,.simplifiedChinese] {
                local.language = language
                let dark = language == .simplifiedChinese
                let lang = dark ? "zh-Hans" : "en"
                let type = DesktopTypography(ui:dark ? 20 : 13,code:dark ? 20 : 13,content:dark ? 24 : 16)
                for package in try fm.contentsOfDirectory(at:folder.appending(path:"packages"),includingPropertiesForKeys:nil) {
                    for group in ["views","widgets"] {
                        let files = try? fm.contentsOfDirectory(at:package.appending(path:group),includingPropertiesForKeys:nil)
                        for file in files ?? [] where file.pathExtension == "json" {
                            for state in ["normal","empty","error","denied"] {
                                let custom = folder.appending(path:package.lastPathComponent+".json")
                                let sample = fm.fileExists(atPath:custom.path) ? custom : folder.appending(path:"sample.json")
                                let args = ["--component-preview",file.path,"--component-language",lang,"--state",state,"--fixture",sample.path]
                                let fixture = try ComponentPreview.Fixture(arguments:args)
                                #expect(!fixture.page.title.contains("@l10n:"))
                                let root = ComponentPreview(arguments:args).previewContent
                                    .frame(width:dark ? 450 : 840)
                                    .background(Color(nsColor:.windowBackgroundColor))
                                    .environment(\.desktopTypography,type)
                                    .environment(\.colorScheme,dark ? .dark : .light)
                                    .font(type.uiFont(.body))
                                let view = NSHostingView(rootView:root)
                                let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
                                window.isReleasedWhenClosed = false
                                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                                window.contentView = view
                                defer { window.close() }
                                view.layoutSubtreeIfNeeded()
                                try await Task.sleep(for:.milliseconds(35))
                                view.layoutSubtreeIfNeeded()
                                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                                view.cacheDisplay(in:view.bounds,to:image)
                                #expect(image.pixelsHigh > 50)
                                let name = [package.lastPathComponent,file.deletingPathExtension().lastPathComponent,lang,state].joined(separator:"-")
                                let png = try #require(image.representation(using:.png,properties:[:]))
                                try png.write(to:output.appending(path:name+".png"))
                                count += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(count >= 48)
        print("Native previews",count)
    }
}

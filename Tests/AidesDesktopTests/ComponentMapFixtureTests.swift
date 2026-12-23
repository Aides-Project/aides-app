#if DEBUG
import AidesCore
import AppKit
import MapKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentMapTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"] != nil))
    func nativeMapClosesWhenEitherParticipantIsRemoved() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"]))
        let files = try LocalImport(at: root).files
        for removeTarget in [true, false] {
            let fixture = Fixture()
            fixture.enabled = ["search", "route", "open"]
            fixture.descriptor = try ComponentJSONDocument.decode(try #require(files["connector/maps.json"]), path:"connector")
            let page = try ComponentJSONDocument.decode(try #require(files["views/maps.json"]), path:"page")
            fixture.locales = .object(["en":try ComponentJSONDocument.decode(try #require(files["locales/en.json"]),path:"en")])
            fixture.next = .object(["page":page])
            await fixture.client.refresh(force:true)
            let origin = PairedDevice(name:fixture.mac.name)
            let workspace = Workspace(preview:true)
            workspace.deviceID = origin.id
            workspace.state.devices = [origin,fixture.mac]
            let panel = ComponentMapPanel(workspace:workspace,client:fixture.client,binding:fixture.binding,title:"Places")
            let view = NSHostingView(rootView:ScrollView { panel }.frame(width:400,height:640))
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                                  styleMask:[.titled],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            func hasMap(_ v:NSView) -> Bool { v is MKMapView || v.subviews.contains(where:hasMap) }
            func waitForMap(_ visible:Bool) async throws {
                for _ in 0..<60 {
                    try await Task.sleep(for:.milliseconds(20))
                    view.layoutSubtreeIfNeeded()
                    if hasMap(view) == visible { return }
                }
                Issue.record("Expected map visibility: \(visible)")
            }
            try await waitForMap(true)
            workspace.state.devices = [removeTarget ? origin : fixture.mac, PairedDevice(name:fixture.mac.name)]
            try await waitForMap(false)
            workspace.state.devices = [origin,fixture.mac]
            try await Task.sleep(for:.milliseconds(120))
            view.layoutSubtreeIfNeeded()
            #expect(!hasMap(view))
            #expect(fixture.requests.map { $0["action"] } == [.string("page")])
        }
    }

    /// Opt-in. Loads only the supplied component and synthetic session.
    /// No device service, location manager, screenshots or persisted map data.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"] != nil))
    func nativeMapLayoutAndLanguages() async throws {
        let root = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_MAPS_FIXTURE"]))
        let source = try LocalImport(at:root)
        let files = source.files
        let connector = try ComponentJSONDocument.decode(try #require(files["connector/maps.json"]),path:"connector")
        for language in ["en","zh-Hans","fr"] {
            let offline = try ComponentPreview.Fixture(arguments:[
                "--component-preview",root.appending(path:"views/maps.json").path,
                "--component-language",language
            ])
            let fixture = Fixture()
            fixture.enabled = MapControl.fields.keys.sorted()
            fixture.descriptor = connector
            await fixture.client.refresh(force:true)
            let session = try ComponentMapSession(client:fixture.client,binding:fixture.binding,
                                                  page:offline.page,origin:fixture.origin,connected:{ _ in true })
            #expect(session.operations == Set(MapControl.fields.keys))
            #expect(session.page.copy.languages.first == (language == "zh-Hans" ? "zh-Hans" : "en"))
            let workspace = Workspace()
            workspace.deviceID = fixture.origin
            workspace.state.devices = [fixture.mac]
            let a = MapPoint(latitude:10,longitude:10)!
            let b = MapPoint(latitude:10.01,longitude:10.02)!
            session.draft.choose(b)
            session.draft.endpoint = .from
            session.draft.choose(a)
            session.draft.apply(.route([a,b],meters:2200,seconds:300))
            for width: CGFloat in [372,720] {
                let narrow = width < 400
                let typography = DesktopTypography(ui:narrow ? 18 : 14,content:narrow ? 21 : 16)
                let content = ComponentMapForm(workspace:workspace,session:session)
                    .padding(16).frame(width:width,alignment:.leading)
                    .environment(\.desktopTypography,typography)
                    .environment(\.desktopAccent,DesktopAccent(narrow ? .orange : .blue))
                    .environment(\.colorScheme,narrow ? .dark : .light)
                    .font(typography.uiFont(.body))
                let view = NSHostingView(rootView:content)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:view.fittingSize),
                                      styleMask:[.titled],backing:.buffered,defer:false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(100))
                view.layoutSubtreeIfNeeded()
                #expect(abs(view.bounds.width - width) < 1)
                func map(_ v: NSView) -> MKMapView? {
                    if let m = v as? MKMapView { return m }
                    for child in v.subviews { if let result = map(child) { return result } }
                    return nil
                }
                let native = try #require(map(view))
                #expect(!native.showsUserLocation)
                #expect(native.bounds.height >= 290 && native.bounds.width <= width)
                #expect(fixture.requests.isEmpty)
            }
            session.close()
        }
    }
}
#endif

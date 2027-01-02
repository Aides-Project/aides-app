#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run alone in the language window test process. The file listing, review,
/// polling and decision are all handled by the same in-memory fixture.
@MainActor
struct FileLocationApprovalWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILE_LOCATION_REVIEW_EVIDENCE"] != nil))
    func dismissAndOpenSameApproval() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_FILE_LOCATION_REVIEW_EVIDENCE"])
        try #require(path.hasPrefix("/") && FileManager.default.fileExists(atPath:path))
        let files = try FileManager.default.contentsOfDirectory(atPath:path)
        try #require(files.isEmpty)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let preferences = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { preferences.removePersistentDomain(forName:domain) }
        var own: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),kAXWindowsAttribute as CFString,&own) != .success {
            NSApplication.shared.finishLaunching()
        }
        for (tag,exit) in [("en","close"),("zh-Hans","escape"),("ar","backdrop")] {
            let language = try #require(AppLanguage(rawValue:tag))
            DesktopLocalization.shared.language = language
            try await review(language,exit:exit,preferences:preferences,folder:URL(filePath:path))
        }
    }

    private func review(_ language: AppLanguage, exit: String, preferences: UserDefaults, folder: URL) async throws {
        let peer = LocationSessionTests.Peer()
        await peer.client.refresh()
        peer.approval = true
        peer.pickupStatus = "waiting"
        let model = peer.browser()
        let workspace = Workspace(preview:true)
        workspace.deviceID = peer.device
        workspace.files.board.host = peer.device
        workspace.files.board.profiles = [.init(peer.device,alias:"Studio")]
        let dark = language.rawValue == "zh-Hans"
        let type = DesktopTypography(ui:language.rawValue == "en" ? 14 : 18)
        let bounds = NSRect(x:8,y:8,width:900,height:740)
        let content = LocationsContent(workspace:workspace,title:"Reports",configure:{}) { model }
            .padding(18).frame(width:bounds.width,height:bounds.height)
            .environment(\.appearsActive,true)
            .environment(\.desktopTypography,type)
            .font(type.uiFont(.body))
            .environment(\.locale,language.locale)
            .environment(\.layoutDirection,language.layoutDirection)
            .environment(\.colorScheme,dark ? .dark : .light)
            .desktopColors()
            .defaultAppStorage(preferences)
        let window = NSWindow(contentRect:bounds,styleMask:.titled,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView:content)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        func wait(_ label: String, _ ready: () -> Bool) async throws {
            for _ in 0..<80 {
                try await Task.sleep(for:.milliseconds(50))
                window.contentView?.layoutSubtreeIfNeeded()
                if ready() { return }
            }
            try #require(ready(),"File review \(language.rawValue) \(label)")
        }
        func press(_ id: String, in owner: NSWindow) async throws {
            let view = try #require(owner.contentView)
            var target: AnyObject?
            try await wait(id) {
                var own: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),kAXWindowsAttribute as CFString,&own)
                _ = view.accessibilityHitTest(owner.convertPoint(toScreen:.init(x:20,y:20)))
                return FollowUpInteractionTests().element(in:view) {
                    guard $0.accessibilityIdentifier?() == id, $0.accessibilityRole?() == .button,
                          $0.isAccessibilityEnabled?() == true else { return false }
                    target = $0
                    return true
                }
            }
            let button = try #require(target)
            try #require(button.accessibilityPerformPress?() == true)
        }
        func capture(_ owner: NSWindow, _ name: String) throws {
            let view = try #require(owner.contentView)
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            let context = try #require(NSGraphicsContext(bitmapImageRep:image))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                view.displayIgnoringOpacity(view.bounds,in:context)
            }
            NSGraphicsContext.restoreGraphicsState()
            let bytes = try #require(image.representation(using:.png,properties:[:]))
            try bytes.write(to:folder.appending(path:"\(language.rawValue)-\(name).png"),options:.withoutOverwriting)
        }

        try await wait("List") { model.locations == [peer.root] && !model.busy }
        model.open(peer.root)
        await model.task?.value
        model.select(peer.file)
        model.perform(.preview)
        try await wait("Review") { window.attachedSheet != nil && model.presentedReview != nil && !model.busy }
        try await Task.sleep(for:.milliseconds(450))
        let sheet = try #require(window.attachedSheet)
        let request = try #require(model.presentedReview)
        switch exit {
        case "escape":
            let event = try #require(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:sheet.windowNumber,context:nil,
                characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53))
            sheet.sendEvent(event)
        case "backdrop":
            for kind in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with:kind,location:NSPoint(x:6,y:6),modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
                    eventNumber:0,clickCount:1,pressure:1))
                NSApp.sendEvent(event)
            }
        default: try await press("component-review-cancel",in:sheet)
        }
        try await wait("Return to file") { window.attachedSheet == nil && model.canReopen }
        try await Task.sleep(for:.milliseconds(250))
        try capture(window,"pending")
        try #require(model.pending?.id == request.id && model.locked)
        try await press("location-open-approval",in:window)
        try await wait("Re-inspection") { window.attachedSheet != nil && model.presentedReview?.id == request.id && !model.busy }
        try await Task.sleep(for:.milliseconds(450))
        let reopened = try #require(window.attachedSheet)
        try capture(reopened,"reopened")
        try #require(peer.reviewCalls.count(where:{ $0["inspect"] == .bool(true) }) == 2)
        try #require(peer.reviewCalls.allSatisfy { $0["allow"] == nil })
        try await press("component-review-deny",in:reopened)
        try await wait("Denied") { window.attachedSheet == nil && !model.busy && model.pending == nil }
        #expect(peer.reviewCalls.compactMap { $0["allow"] } == [.bool(false)])
        #expect(peer.reviewCalls.allSatisfy { $0["approval"] == .string(request.id.uuidString) })
        #expect(peer.requests.compactMap(\.action) == [.browse,.preview])
        print("File review \(language.rawValue) \(exit) → reopened the same receipt; 2 inspections, 1 explicit denial, 1 original operation.")
    }
}
#endif

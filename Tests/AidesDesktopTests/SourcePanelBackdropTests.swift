#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
struct SourcePanelBackdropTests {
    private func window(width: CGFloat = 820) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 25, y: 140, width: width, height: 520),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        return window
    }

    private func click(_ parent: NSWindow, point: NSPoint = NSPoint(x: 4, y: 180), count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(550)) }

    private func capture(_ window: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_SOURCE_PANEL_EVIDENCE"] else { return }
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try #require(image.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appending(path: name + ".png"))
    }

    private final class State: ObservableObject {
        @Published var notice = false
        var dismissed = 0
    }

    private struct NoticeFixture: View {
        @ObservedObject var state: State

        var body: some View {
            Text("Workspace").frame(width: 820, height: 520)
                .sheet(isPresented: $state.notice, onDismiss: { state.dismissed += 1 }) {
                    WorkspaceInformationSheet(message: "Could not export canvas")
                }
        }
    }

    @Test func swiftUINoticeReturnsToTheSameWindowExactlyOnce() async throws {
        let root = window()
        defer { root.close() }
        let state = State()
        root.contentView = NSHostingView(rootView: NoticeFixture(state: state))
        try await settle()
        state.notice = true
        try await settle()
        let notice = try #require(root.attachedSheet)
        try capture(notice, name: "notice-swiftui")
        try click(root)
        try click(root, count: 2)
        try await settle()
        #expect(!state.notice && state.dismissed == 1 && root.attachedSheet == nil)
    }

    // Requires an interactive desktop with a working AppKit save-panel service.
    // Some headless test processes block inside NSSavePanel.init itself.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_SOURCE_SAVE_PANEL"] == "1"))
    func systemSavePanelShieldsReaderUntilExplicitCancellation() async throws {
        if !NSApplication.shared.isRunning { NSApp.finishLaunching() }
        let root = window()
        defer { root.close() }
        let document = try ChatDocument(bytes: Data("Example".utf8), ext: "txt", name: "Example.txt")
        let preview = Task { await ChatLocalDocumentButton.preview(document, in: root) }
        try await settle()
        let panel = try #require(root.attachedSheet as? NSPanel)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { _ = rmdir(folder.path) }
        let picker = ReadingExport(basename: "Example", suffix: "txt", scope: "Fixture").panel()
        picker.directoryURL = folder
        let absent = await SourcePanel.present(picker, in: nil)
        #expect(!absent && panel.attachedSheet == nil)
        let saving = Task { await SourcePanel.present(picker, in: panel) }
        defer { saving.cancel() }
        try await settle()
        let system = try #require(panel.attachedSheet)
        try click(root)
        try await settle()
        #expect(root.attachedSheet === panel && panel.attachedSheet === system)
        picker.cancel(nil)
        try await settle()
        try #require(panel.attachedSheet == nil && root.attachedSheet === panel)
        let approved = await saving.value
        #expect(!approved)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        try click(root)
        try await settle()
        try #require(root.attachedSheet == nil)
        await preview.value
    }

    @Test func localDocumentReaderProtectsDecisionAndOnlyClosesItsOwnPanel() async throws {
        let root = window()
        let other = window(width: 420)
        defer { root.close(); other.close() }
        let document = try ChatDocument(bytes: Data("Local preview\n仅本机".utf8), ext: "txt", name: "Example.txt")
        let first = Task { await ChatLocalDocumentButton.preview(document, in: root) }
        let second = Task { await ChatLocalDocumentButton.preview(document, in: other) }
        try await settle()
        let panel = try #require(root.attachedSheet as? NSPanel)
        let peer = try #require(other.attachedSheet as? NSPanel)
        try capture(panel, name: "reader")
        try capture(peer, name: "reader-narrow")
        // Pressing in the reader, including its padding, is not a backdrop hit.
        try click(root, point: NSPoint(x: 60, y: 140))
        #expect(root.attachedSheet === panel)
        let decision = try SensitiveMessageReview.panel(text: "Example", provider: "Test",
                                                         model: "Local fixture", type: DesktopTypography())
        var replies = [NSApplication.ModalResponse]()
        decision.beginSheetModal(for: panel) { replies.append($0) }
        try await settle()
        try #require(panel.attachedSheet === decision.window)
        try click(root)
        try click(panel)
        try await settle()
        #expect(panel.attachedSheet === decision.window && root.attachedSheet === panel)
        #expect(replies.isEmpty)
        panel.endSheet(decision.window, returnCode: .cancel)
        try await settle()
        #expect(replies == [.cancel])
        try click(root)
        try click(root, count: 2)
        try await settle()
        try #require(root.attachedSheet == nil && panel.contentView == nil)
        #expect(other.attachedSheet === peer)
        try click(other)
        try await settle()
        try #require(other.attachedSheet == nil && peer.contentView == nil)
        await first.value
        await second.value
    }

    @Test func informationDoesNotDismissReaderOrReplaceADecision() async throws {
        let root = window()
        defer { root.close() }
        let document = try ChatDocument(bytes: Data("Local".utf8), ext: "txt", name: "Example.txt")
        let preview = Task { await ChatLocalDocumentButton.preview(document, in: root) }
        try await settle()
        let panel = try #require(root.attachedSheet as? NSPanel)
        await SourcePanel.showInformation("Late", detail: "Must not be queued", in: root)
        let notice = Task { await SourcePanel.showInformation("Preview", detail: "Cannot preview this file.", in: panel) }
        try await settle()
        let child = try #require(panel.attachedSheet)
        try #require(child.frame.width > 250 && child.frame.height > 80)
        try capture(child, name: "notice")
        try click(root)
        try click(root, count: 2)
        try await settle()
        try #require(panel.attachedSheet == nil && root.attachedSheet === panel)
        await notice.value
        try click(root)
        try await settle()
        try #require(root.attachedSheet == nil)
        await preview.value
    }
}
#endif

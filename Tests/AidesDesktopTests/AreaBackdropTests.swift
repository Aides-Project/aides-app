#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Render production sheet bodies on a synthetic, unpaired workspace. Exercise
/// entry-specific guards via local events, including a nested system alert.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct AreaBackdropTests {
    private final class Fixture: ObservableObject {
        @Published var shown = false
        @Published var review: OfficialInstallRequest?
        @Published var saving = false
        var closed = 0
        var actions = 0
    }

    private struct Root<Content: View>: View {
        @ObservedObject var fixture: Fixture
        @ViewBuilder var sheet: (Binding<OfficialInstallRequest?>) -> Content

        var body: some View {
            Color.clear
                .frame(width: 1280, height: 900)
                .contentShape(.rect)
                .onTapGesture { fixture.actions += 1 }
                .sheet(isPresented: $fixture.shown, onDismiss: { fixture.closed += 1 }) {
                    sheet($fixture.review)
                }
        }
    }

    private func present<Content: View>(_ fixture: Fixture,
        @ViewBuilder body: @escaping (Binding<OfficialInstallRequest?>) -> Content
    ) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 10, y: 10, width: 1280, height: 900),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: Root(fixture: fixture, sheet: body))
        window.orderBack(nil)
        do {
            try await settle()
            fixture.shown = true
            try await settle()
            try #require(window.attachedSheet != nil)
            return window
        } catch {
            window.close()
            throw error
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    private func click(_ window: NSWindow, at point: NSPoint = NSPoint(x: 6, y: 6)) async throws {
        try send(.leftMouseDown, window, point)
        try send(.leftMouseUp, window, point)
        try await settle()
    }

    private func send(_ kind: NSEvent.EventType, _ window: NSWindow, _ point: NSPoint) throws {
        let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(event)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func workspace() -> Workspace {
        let workspace = Workspace(preview: true)
        workspace.deviceID = UUID()
        workspace.state = AppState()
        let area = Area(name: "Sample", icon: .book, sortOrder: 0)
        workspace.state.areas = [area]
        workspace.state.projects = [Project(name: "Sample project", areaID: area.id)]
        return workspace
    }

    @Test func activityAndContextCloseWithoutNavigationOrCreation() async throws {
        let workspace = workspace()
        let area = try #require(workspace.state.areas.first)
        let project = try #require(workspace.state.projects.first)
        let session = try #require(ChatSession(workspace))
        for page in 0...4 {
            let fixture = Fixture()
            let window = try await present(fixture) { _ in
                switch page {
                case 0:
                    ProjectActivitySheet(workspace: workspace, session: session, area: area.id,
                                         project: project.id) { _ in fixture.actions += 1 }
                case 1:
                    ContextSettingsSheet(workspace: workspace, area: area.id)
                case 2:
                    ContextSettingsSheet(workspace: workspace, area: area.id, project: project.id)
                case 3:
                    NewAreaSheet(workspace: workspace) { _ in fixture.actions += 1 }
                default:
                    NewProjectSheet(workspace: workspace, areaID: area.id)
                }
            }
            defer { window.close() }
            let sheet = try #require(window.attachedSheet)
            try await click(sheet)
            #expect(fixture.shown && fixture.closed == 0)
            try await click(window)
            #expect(!fixture.shown && fixture.closed == 1)
            #expect(window.attachedSheet == nil && fixture.actions == 0)
        }
        #expect(workspace.state.projects.map(\.id) == [project.id] && workspace.state.areas.map(\.id) == [area.id])
    }

    @Test func projectDraftWaitsForExplicitDiscardAndPreservesTextOnKeep() async throws {
        let workspace = workspace()
        let area = try #require(workspace.state.areas.first)
        let fixture = Fixture()
        let window = try await present(fixture) { _ in
            NewProjectSheet(workspace: workspace, areaID: area.id)
        }
        defer { window.close() }
        let sheet = try #require(window.attachedSheet)
        let content = try #require(sheet.contentView)
        let field = try #require(descendants(content).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        try #require(sheet.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let value = "项目草稿 Draft"
        editor.insertText(value, replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        for keep in [true, false] {
            try await click(window)
            let alert = try #require(sheet.attachedSheet)
            try await click(window)
            #expect(sheet.attachedSheet === alert && window.attachedSheet === sheet)
            #expect(fixture.shown && fixture.closed == 0 && fixture.actions == 0)
            let alertContent = try #require(alert.contentView)
            let label = keep ? L10n.text("Keep editing") : L10n.text("Discard changes")
            let button = try #require(descendants(alertContent).compactMap { $0 as? NSButton }.first { $0.title == label })
            button.performClick(nil)
            try await settle()
            if keep {
                #expect(sheet.attachedSheet == nil && fixture.shown)
                #expect(field.stringValue == value || editor.string == value)
            }
        }
        #expect(fixture.closed == 1 && fixture.actions == 0 && !fixture.shown)
        #expect(workspace.state.projects.count == 1)
    }

    @Test func reviewLeavesOnlyTheReviewAndUninstallNoticeStaysInline() async throws {
        let workspace = workspace()
        let fixture = Fixture()
        let client = ComponentClient(area: nil) { input in
            if !["revision", "catalog", "index"].contains(input["action"]?.stringValue ?? "") {
                fixture.actions += 1
            }
            throw ServerError.invalidResponse
        }
        let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
        model.start(on: .installed)
        let window = try await present(fixture) { review in
            WorkspaceComponents(workspace: workspace, review: review, model: model)
        }
        defer { window.close() }
        let center = try #require(window.attachedSheet)
        model.uninstallIssue = "Pending cleanup"
        try await settle()
        #expect(center.attachedSheet == nil)
        fixture.review = OfficialInstallRequest(id: "calendar")
        try await settle()
        try #require(center.attachedSheet != nil)
        try await click(center)
        #expect(center.attachedSheet == nil && fixture.review == nil)
        #expect(window.attachedSheet === center && fixture.shown && fixture.closed == 0)
        #expect(model.page == .installed && model.uninstallIssue == "Pending cleanup")
        try await click(window)
        #expect(fixture.closed == 1 && fixture.actions == 0 && !fixture.shown)
    }

    private struct ScopedEditor: View {
        let workspace: Workspace
        @SwiftUI.State private var draft = ""

        var body: some View {
            TextField("Draft", text: $draft)
                .frame(width: 340, height: 180)
                .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace))
        }
    }

    @Test func replacementLeaseRetiresThePressWithoutRemountingTheEditor() async throws {
        let workspace = workspace()
        let fixture = Fixture()
        let window = try await present(fixture) { _ in ScopedEditor(workspace: workspace) }
        defer { window.close() }
        let sheet = try #require(window.attachedSheet)
        let content = try #require(sheet.contentView)
        let field = try #require(descendants(content).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        try #require(sheet.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("草稿", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        let point = NSPoint(x: 6, y: 6)
        try send(.leftMouseDown, window, point)
        workspace.deviceID = UUID()
        try await settle()
        try send(.leftMouseUp, window, point)
        try await settle()
        #expect(window.attachedSheet === sheet && fixture.shown && fixture.closed == 0)
        #expect(field.window === sheet && field.currentEditor() === editor && editor.string == "草稿")
        try await click(window)
        #expect(!fixture.shown && fixture.closed == 1 && fixture.actions == 0)
    }

    @Test func centerSettingsFollowTheCurrentBusyState() async throws {
        let workspace = workspace()
        let fixture = Fixture()
        let client = ComponentClient(area: nil) { _ in throw ServerError.invalidResponse }
        let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
        fixture.saving = true
        let window = try await present(fixture) { _ in
            CenterSettingsPanel(name: "Sample") {
                Text("Profile").preference(key: SettingsBusyKey.self, value: fixture.saving)
            }.environment(model)
        }
        defer { window.close() }
        try await click(window)
        #expect(fixture.shown && fixture.closed == 0)
        fixture.saving = false
        try await settle()
        try await click(window)
        #expect(!fixture.shown && fixture.closed == 1 && fixture.actions == 0)
    }
}
#endif
